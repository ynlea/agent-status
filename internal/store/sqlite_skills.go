package store

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

var (
	// ErrSkillInvalidInput 表示技能管理控制面请求参数不合法。
	ErrSkillInvalidInput = errors.New("invalid skill input")
	// ErrSkillNotFound 表示目标技能记录、分配、私有源或设备不存在。
	ErrSkillNotFound = errors.New("skill resource not found")
	// ErrSkillConflict 表示技能写操作与现有唯一性或状态约束冲突。
	ErrSkillConflict = errors.New("skill conflict")
)

func skillInvalidErr(format string, args ...interface{}) error {
	return fmt.Errorf("%w: "+format, append([]interface{}{ErrSkillInvalidInput}, args...)...)
}

func skillNotFoundErr(format string, args ...interface{}) error {
	return fmt.Errorf("%w: "+format, append([]interface{}{ErrSkillNotFound}, args...)...)
}

func skillConflictErr(format string, args ...interface{}) error {
	return fmt.Errorf("%w: "+format, append([]interface{}{ErrSkillConflict}, args...)...)
}

func skillSourceTokenAAD(sourceID string) string {
	return "skill_source_token:" + sourceID
}

func isValidSkillSHA256(raw string) bool {
	if len(raw) != 64 {
		return false
	}
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func hasSkillControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func isSafeSkillResourceID(id string) bool {
	if len(id) == 0 || len(id) > 128 {
		return false
	}
	if id == "." || id == ".." || strings.Contains(id, "..") || strings.ContainsAny(id, "/\\ \t\r\n") || hasSkillControlChars(id) {
		return false
	}
	return true
}

func sanitizeSkillIDSegment(raw string) string {
	raw = strings.TrimSpace(raw)
	var b strings.Builder
	b.Grow(len(raw))
	clean := true
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' {
			b.WriteByte(c)
		} else {
			clean = false
			b.WriteByte('_')
		}
	}
	out := strings.Trim(b.String(), "._")
	if out == "" || !clean || len(out) > 32 {
		sum := sha256.Sum256([]byte(raw))
		if out == "" {
			return hex.EncodeToString(sum[:6])
		}
		if len(out) > 20 {
			out = out[:20]
		}
		return out + "_" + hex.EncodeToString(sum[:4])
	}
	return out
}

// DefaultSkillRecordID 按作用域与 slug 推导稳定且 URL 路径安全的默认技能记录 ID。
func DefaultSkillRecordID(scope, machineID, projectID, slug string) string {
	switch scope {
	case apitypes.SkillScopeDeviceLocal:
		return "local_" + sanitizeSkillIDSegment(machineID) + "_" + slug
	case apitypes.SkillScopeProject:
		return "project_" + sanitizeSkillIDSegment(projectID) + "_" + slug
	default:
		return slug
	}
}

func skillAssignmentCompositeKey(skillID, machineID, clientID, targetKey, scope, projectID string) string {
	return strings.Join([]string{skillID, machineID, clientID, targetKey, scope, projectID}, "\x00")
}

func deterministicSkillAssignmentID(skillID, machineID, clientID, targetKey, scope, projectID string) string {
	sum := sha256.Sum256([]byte(skillAssignmentCompositeKey(skillID, machineID, clientID, targetKey, scope, projectID)))
	return "asg_" + hex.EncodeToString(sum[:8])
}

func newSkillSourceID() string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("src_%d", time.Now().UTC().UnixNano())
	}
	return "src_" + hex.EncodeToString(b[:])
}

// ValidateAndNormalizeSkillSettings 校验并规范化技能管理全局设置。
func ValidateAndNormalizeSkillSettings(s apitypes.SkillSettings) (apitypes.SkillSettings, error) {
	s.DefaultDeployMode = apitypes.NormalizeSkillDeployMode(s.DefaultDeployMode)
	if !apitypes.ValidSkillDeployMode(s.DefaultDeployMode) {
		return apitypes.SkillSettings{}, skillInvalidErr("invalid default_deploy_mode %q", s.DefaultDeployMode)
	}
	if s.UpdateCheckIntervalHours == 0 {
		s.UpdateCheckIntervalHours = apitypes.SkillDefaultUpdateIntervalHours
	}
	if s.UpdateCheckIntervalHours < 1 || s.UpdateCheckIntervalHours > 720 {
		return apitypes.SkillSettings{}, skillInvalidErr("update_check_interval_hours must be in [1..720]")
	}
	if s.MaxBundleCompressedBytes == 0 {
		s.MaxBundleCompressedBytes = apitypes.SkillDefaultMaxCompressedBytes
	}
	if s.MaxBundleCompressedBytes < 1024 || s.MaxBundleCompressedBytes > 100<<20 {
		return apitypes.SkillSettings{}, skillInvalidErr("max_bundle_compressed_bytes must be in [1024..104857600]")
	}
	if s.MaxBundleUncompressedBytes == 0 {
		s.MaxBundleUncompressedBytes = apitypes.SkillDefaultMaxUncompressedBytes
	}
	if s.MaxBundleUncompressedBytes < 1024 || s.MaxBundleUncompressedBytes > 256<<20 {
		return apitypes.SkillSettings{}, skillInvalidErr("max_bundle_uncompressed_bytes must be in [1024..268435456]")
	}
	if s.MaxBundleFileCount == 0 {
		s.MaxBundleFileCount = apitypes.SkillDefaultMaxFileCount
	}
	if s.MaxBundleFileCount < 1 || s.MaxBundleFileCount > 5000 {
		return apitypes.SkillSettings{}, skillInvalidErr("max_bundle_file_count must be in [1..5000]")
	}
	if s.MaxSnapshotsPerMachine == 0 {
		s.MaxSnapshotsPerMachine = apitypes.SkillMaxSnapshotsPerMachine
	}
	if s.MaxSnapshotsPerMachine < 1 || s.MaxSnapshotsPerMachine > 100 {
		return apitypes.SkillSettings{}, skillInvalidErr("max_snapshots_per_machine must be in [1..100]")
	}

	if len(s.WorkspaceAgents) > 0 {
		normWorkspace := make(map[string][]string, len(s.WorkspaceAgents))
		for rawMid, list := range s.WorkspaceAgents {
			mid := strings.TrimSpace(rawMid)
			if mid == "" {
				continue
			}
			seen := make(map[string]struct{}, len(list))
			normList := make([]string, 0, len(list))
			for _, rawCID := range list {
				cid := strings.ToLower(strings.TrimSpace(rawCID))
				if cid == "" {
					continue
				}
				if !isSafeSkillResourceID(cid) {
					return apitypes.SkillSettings{}, skillInvalidErr("invalid workspace agent id %q for machine %q", rawCID, mid)
				}
				if _, dup := seen[cid]; dup {
					continue
				}
				seen[cid] = struct{}{}
				normList = append(normList, cid)
			}
			sort.Strings(normList)
			// 保留空切片 []string{}，用于区分「尚未初始化（沿用已接入兼容推导）」与「用户主动移除了该设备全部代理」。
			normWorkspace[mid] = normList
		}
		if len(normWorkspace) > 0 {
			s.WorkspaceAgents = normWorkspace
		} else {
			s.WorkspaceAgents = nil
		}
	} else {
		s.WorkspaceAgents = nil
	}

	if len(s.ManagedClients) > 0 {
		normManaged := make(map[string][]string, len(s.ManagedClients))
		for rawMid, list := range s.ManagedClients {
			mid := strings.TrimSpace(rawMid)
			if mid == "" {
				continue
			}
			seen := make(map[string]struct{}, len(list))
			normList := make([]string, 0, len(list))
			for _, rawCID := range list {
				cid := strings.ToLower(strings.TrimSpace(rawCID))
				if cid == "" {
					continue
				}
				if !isSafeSkillResourceID(cid) {
					return apitypes.SkillSettings{}, skillInvalidErr("invalid managed client id %q for machine %q", rawCID, mid)
				}
				if _, dup := seen[cid]; dup {
					continue
				}
				seen[cid] = struct{}{}
				normList = append(normList, cid)
			}
			if len(normList) > 0 {
				sort.Strings(normList)
				normManaged[mid] = normList
			}
		}
		if len(normManaged) > 0 {
			s.ManagedClients = normManaged
		} else {
			s.ManagedClients = nil
		}
	} else {
		s.ManagedClients = nil
	}

	if len(s.AgentDeployModes) > 0 {
		normModes := make(map[string]string, len(s.AgentDeployModes))
		for k, v := range s.AgentDeployModes {
			cid := strings.ToLower(strings.TrimSpace(k))
			if cid == "" {
				continue
			}
			mode := apitypes.NormalizeSkillDeployMode(v)
			if !apitypes.ValidSkillDeployMode(mode) {
				return apitypes.SkillSettings{}, skillInvalidErr("invalid deploy mode %q for client %q", v, cid)
			}
			normModes[cid] = mode
		}
		if len(normModes) > 0 {
			s.AgentDeployModes = normModes
		} else {
			s.AgentDeployModes = nil
		}
	} else {
		s.AgentDeployModes = nil
	}

	if len(s.CustomClients) > 0 {
		seen := make(map[string]struct{}, len(s.CustomClients))
		normClients := make([]apitypes.SkillCustomClientConfig, 0, len(s.CustomClients))
		for _, c := range s.CustomClients {
			c.ID = strings.ToLower(strings.TrimSpace(c.ID))
			if !apitypes.ValidSkillSlug(c.ID) {
				return apitypes.SkillSettings{}, skillInvalidErr("custom client id %q must be a valid slug", c.ID)
			}
			if _, dup := seen[c.ID]; dup {
				return apitypes.SkillSettings{}, skillInvalidErr("duplicate custom client id %q", c.ID)
			}
			seen[c.ID] = struct{}{}
			c.DisplayName = strings.TrimSpace(c.DisplayName)
			if c.DisplayName == "" {
				c.DisplayName = c.ID
			}
			c.GlobalPath = strings.TrimSpace(c.GlobalPath)
			c.ProjectPath = strings.TrimSpace(c.ProjectPath)
			if c.GlobalPath == "" && c.ProjectPath == "" {
				return apitypes.SkillSettings{}, skillInvalidErr("custom client %q requires global_path or project_path", c.ID)
			}
			c.DeployMode = apitypes.NormalizeSkillDeployMode(c.DeployMode)
			if !apitypes.ValidSkillDeployMode(c.DeployMode) {
				return apitypes.SkillSettings{}, skillInvalidErr("custom client %q invalid deploy_mode %q", c.ID, c.DeployMode)
			}
			if c.MaxScanDepth < 0 || c.MaxScanDepth > 10 {
				return apitypes.SkillSettings{}, skillInvalidErr("custom client %q max_scan_depth must be in [0..10]", c.ID)
			}
			c.Platform = strings.ToLower(strings.TrimSpace(c.Platform))
			if c.Platform != "" && c.Platform != "linux" && c.Platform != "darwin" && c.Platform != "windows" {
				return apitypes.SkillSettings{}, skillInvalidErr("custom client %q invalid platform %q", c.ID, c.Platform)
			}
			c.Notes = strings.TrimSpace(c.Notes)
			normClients = append(normClients, c)
		}
		sort.Slice(normClients, func(i, j int) bool { return normClients[i].ID < normClients[j].ID })
		s.CustomClients = normClients
	} else {
		s.CustomClients = nil
	}
	return s, nil
}

// ValidateAndNormalizeSkillRecord 校验并深拷贝单条技能记录。
func ValidateAndNormalizeSkillRecord(r apitypes.SkillRecord) (apitypes.SkillRecord, error) {
	r.Slug = strings.ToLower(strings.TrimSpace(r.Slug))
	if !apitypes.ValidSkillSlug(r.Slug) {
		return apitypes.SkillRecord{}, skillInvalidErr("invalid skill slug %q", r.Slug)
	}
	r.Scope = strings.ToLower(strings.TrimSpace(r.Scope))
	if r.Scope == "" {
		r.Scope = apitypes.SkillScopeGlobal
	}
	if !apitypes.ValidSkillScope(r.Scope) {
		return apitypes.SkillRecord{}, skillInvalidErr("invalid skill scope %q", r.Scope)
	}
	r.MachineID = strings.TrimSpace(r.MachineID)
	r.ProjectID = strings.TrimSpace(r.ProjectID)
	switch r.Scope {
	case apitypes.SkillScopeGlobal:
		r.MachineID = ""
		r.ProjectID = ""
	case apitypes.SkillScopeDeviceLocal:
		if r.MachineID == "" {
			return apitypes.SkillRecord{}, skillInvalidErr("machine_id is required when scope=device_local")
		}
		r.ProjectID = ""
	case apitypes.SkillScopeProject:
		if r.ProjectID == "" {
			return apitypes.SkillRecord{}, skillInvalidErr("project_id is required when scope=project")
		}
		r.MachineID = ""
	}

	r.ID = strings.TrimSpace(r.ID)
	if r.ID == "" {
		r.ID = DefaultSkillRecordID(r.Scope, r.MachineID, r.ProjectID, r.Slug)
	}
	if !isSafeSkillResourceID(r.ID) {
		return apitypes.SkillRecord{}, skillInvalidErr("invalid skill id %q", r.ID)
	}

	r.Name = strings.TrimSpace(r.Name)
	if r.Name == "" {
		r.Name = r.Slug
	}
	r.Description = strings.TrimSpace(r.Description)
	r.License = strings.TrimSpace(r.License)
	r.Compatibility = strings.TrimSpace(r.Compatibility)
	r.Version = strings.TrimSpace(r.Version)

	if strings.TrimSpace(r.DeployMode) != "" {
		r.DeployMode = apitypes.NormalizeSkillDeployMode(r.DeployMode)
		if !apitypes.ValidSkillDeployMode(r.DeployMode) {
			return apitypes.SkillRecord{}, skillInvalidErr("invalid deploy_mode %q", r.DeployMode)
		}
	} else {
		r.DeployMode = ""
	}

	r.BundleSHA256 = strings.ToLower(strings.TrimSpace(r.BundleSHA256))
	if r.BundleSHA256 != "" && !isValidSkillSHA256(r.BundleSHA256) {
		return apitypes.SkillRecord{}, skillInvalidErr("invalid bundle_sha256 %q", r.BundleSHA256)
	}
	r.TreeSHA256 = strings.ToLower(strings.TrimSpace(r.TreeSHA256))
	if r.TreeSHA256 != "" && !isValidSkillSHA256(r.TreeSHA256) {
		return apitypes.SkillRecord{}, skillInvalidErr("invalid tree_sha256 %q", r.TreeSHA256)
	}

	r.Audit.RiskLevel = strings.ToLower(strings.TrimSpace(r.Audit.RiskLevel))
	if r.Audit.RiskLevel == "" {
		r.Audit.RiskLevel = apitypes.SkillAuditSeverityNone
	}
	if !apitypes.ValidSkillAuditSeverity(r.Audit.RiskLevel) {
		return apitypes.SkillRecord{}, skillInvalidErr("invalid audit risk_level %q", r.Audit.RiskLevel)
	}

	if r.FileCount == 0 && len(r.Files) > 0 {
		r.FileCount = len(r.Files)
	}
	if r.TotalBytes == 0 && len(r.Files) > 0 {
		var sum int64
		for _, f := range r.Files {
			sum += f.Size
		}
		r.TotalBytes = sum
	}
	r.Origin.Kind = strings.ToLower(strings.TrimSpace(r.Origin.Kind))
	r.Origin.RepoURL = strings.TrimSpace(r.Origin.RepoURL)
	r.Origin.SourceID = strings.TrimSpace(r.Origin.SourceID)
	r.Origin.FetcherMachineID = strings.TrimSpace(r.Origin.FetcherMachineID)

	r.Tags = normalizeStringSliceLower(r.Tags)
	r.AllowedTools = cloneStringSlice(r.AllowedTools)
	r.Metadata = cloneStringMap(r.Metadata)
	r.Extensions = cloneAnyMap(r.Extensions)
	r.Files = cloneSkillFileEntries(r.Files)
	r.Audit = cloneSkillAuditSummary(r.Audit)
	if r.LastCheckedAt != nil {
		t := r.LastCheckedAt.UTC()
		r.LastCheckedAt = &t
	}
	return r, nil
}

// ValidateAndNormalizeSkillAssignment 校验并规范化单条技能代理分配记录。
func ValidateAndNormalizeSkillAssignment(a apitypes.SkillAssignment) (apitypes.SkillAssignment, error) {
	a.SkillID = strings.TrimSpace(a.SkillID)
	if a.SkillID == "" || !isSafeSkillResourceID(a.SkillID) {
		return apitypes.SkillAssignment{}, skillInvalidErr("valid skill_id is required")
	}
	a.MachineID = strings.TrimSpace(a.MachineID)
	if a.MachineID == "*" {
		a.MachineID = ""
	}
	a.ClientID = strings.ToLower(strings.TrimSpace(a.ClientID))
	if a.ClientID == "" || hasSkillControlChars(a.ClientID) || strings.ContainsAny(a.ClientID, `/\`) {
		return apitypes.SkillAssignment{}, skillInvalidErr("valid client_id is required")
	}
	a.TargetKey = strings.TrimSpace(a.TargetKey)
	a.ProjectID = strings.TrimSpace(a.ProjectID)
	a.Scope = strings.ToLower(strings.TrimSpace(a.Scope))
	if a.Scope == "" {
		if a.ProjectID != "" {
			a.Scope = apitypes.SkillScopeProject
		} else {
			a.Scope = apitypes.SkillScopeGlobal
		}
	}
	if a.Scope != apitypes.SkillScopeGlobal && a.Scope != apitypes.SkillScopeProject {
		return apitypes.SkillAssignment{}, skillInvalidErr("assignment scope must be global or project, got %q", a.Scope)
	}
	if a.Scope == apitypes.SkillScopeProject {
		if a.ProjectID == "" {
			return apitypes.SkillAssignment{}, skillInvalidErr("project_id is required when assignment scope=project")
		}
	} else {
		a.ProjectID = ""
	}

	if strings.TrimSpace(a.DeployMode) != "" {
		a.DeployMode = apitypes.NormalizeSkillDeployMode(a.DeployMode)
		if !apitypes.ValidSkillDeployMode(a.DeployMode) {
			return apitypes.SkillAssignment{}, skillInvalidErr("invalid assignment deploy_mode %q", a.DeployMode)
		}
	} else {
		a.DeployMode = ""
	}

	a.ID = strings.TrimSpace(a.ID)
	if a.ID == "" {
		a.ID = deterministicSkillAssignmentID(a.SkillID, a.MachineID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID)
	} else if !isSafeSkillResourceID(a.ID) {
		return apitypes.SkillAssignment{}, skillInvalidErr("invalid assignment id %q", a.ID)
	}
	return a, nil
}

// ValidateAndNormalizeSkillSource 校验并规范化自定义私有 Git 技能源元数据。
func ValidateAndNormalizeSkillSource(src apitypes.SkillSource) (apitypes.SkillSource, error) {
	src.ID = strings.ToLower(strings.TrimSpace(src.ID))
	if src.ID == "" {
		src.ID = newSkillSourceID()
	}
	if !isSafeSkillResourceID(src.ID) {
		return apitypes.SkillSource{}, skillInvalidErr("invalid source id %q", src.ID)
	}
	src.Name = strings.TrimSpace(src.Name)
	if src.Name == "" {
		src.Name = src.ID
	}
	src.Kind = strings.ToLower(strings.TrimSpace(src.Kind))
	if src.Kind == "" {
		src.Kind = apitypes.SkillSourceKindPrivateGit
	}
	switch src.Kind {
	case apitypes.SkillSourceKindPrivateGit, apitypes.SkillSourceKindGit, apitypes.SkillSourceKindGitHub, apitypes.SkillSourceKindMarket:
	default:
		return apitypes.SkillSource{}, skillInvalidErr("unsupported source kind %q", src.Kind)
	}
	src.RepoURL = strings.TrimSpace(src.RepoURL)
	if src.RepoURL == "" {
		return apitypes.SkillSource{}, skillInvalidErr("repo_url is required")
	}
	if hasSkillControlChars(src.RepoURL) || strings.HasPrefix(src.RepoURL, "-") {
		return apitypes.SkillSource{}, skillInvalidErr("unsafe repo_url")
	}
	lowerURL := strings.ToLower(src.RepoURL)
	if strings.HasPrefix(lowerURL, "file:") || strings.HasPrefix(lowerURL, "ext::") || strings.HasPrefix(lowerURL, "git::") || strings.HasPrefix(lowerURL, "fd::") {
		return apitypes.SkillSource{}, skillInvalidErr("unsupported repo_url scheme")
	}
	src.DefaultBranch = strings.TrimSpace(src.DefaultBranch)
	if strings.HasPrefix(src.DefaultBranch, "-") || strings.Contains(src.DefaultBranch, "..") || hasSkillControlChars(src.DefaultBranch) {
		return apitypes.SkillSource{}, skillInvalidErr("unsafe default_branch %q", src.DefaultBranch)
	}
	src.Subpath = strings.TrimSpace(src.Subpath)
	if strings.HasPrefix(src.Subpath, "-") || strings.Contains(src.Subpath, "..") || hasSkillControlChars(src.Subpath) {
		return apitypes.SkillSource{}, skillInvalidErr("unsafe subpath %q", src.Subpath)
	}
	src.AuthType = strings.ToLower(strings.TrimSpace(src.AuthType))
	if src.AuthType == "" {
		src.AuthType = apitypes.SkillSourceAuthNone
	}
	switch src.AuthType {
	case apitypes.SkillSourceAuthNone, apitypes.SkillSourceAuthToken, apitypes.SkillSourceAuthBasic, apitypes.SkillSourceAuthSSH:
	default:
		return apitypes.SkillSource{}, skillInvalidErr("invalid auth_type %q", src.AuthType)
	}
	src.SecretName = strings.TrimSpace(src.SecretName)
	if src.SecretName != "" {
		name, err := ValidateMCPSecretName(src.SecretName)
		if err != nil {
			return apitypes.SkillSource{}, skillInvalidErr("invalid secret_name %q", src.SecretName)
		}
		src.SecretName = name
	}
	src.FetcherMachineID = strings.TrimSpace(src.FetcherMachineID)
	src.Description = strings.TrimSpace(src.Description)
	src.LastError = strings.TrimSpace(src.LastError)
	if src.LastSyncedAt != nil {
		t := src.LastSyncedAt.UTC()
		src.LastSyncedAt = &t
	}
	return src, nil
}

// ComputeSkillConfigHash 对技能同步信封核心字段计算确定性 SHA-256（忽略生成时间戳）。
func ComputeSkillConfigHash(env apitypes.SkillConfigSyncEnvelope) string {
	canon := struct {
		Version         int64                      `json:"version"`
		MachineID       string                     `json:"machine_id"`
		Settings        apitypes.SkillSettings     `json:"settings"`
		Skills          []apitypes.SkillRecord     `json:"skills"`
		Assignments     []apitypes.SkillAssignment `json:"assignments"`
		Sources         []apitypes.SkillSource     `json:"sources,omitempty"`
		ProjectRoots    map[string]string          `json:"project_roots,omitempty"`
		ResolvedSecrets map[string]string          `json:"resolved_secrets,omitempty"`
	}{
		Version:         env.Version,
		MachineID:       env.MachineID,
		Settings:        env.Settings,
		Skills:          env.Skills,
		Assignments:     env.Assignments,
		Sources:         env.Sources,
		ProjectRoots:    env.ProjectRoots,
		ResolvedSecrets: env.ResolvedSecrets,
	}
	b, _ := json.Marshal(canon)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func cloneAnyMap(in map[string]any) map[string]any {
	if len(in) == 0 {
		return nil
	}
	b, err := json.Marshal(in)
	if err != nil {
		out := make(map[string]any, len(in))
		for k, v := range in {
			out[k] = v
		}
		return out
	}
	var out map[string]any
	if err := json.Unmarshal(b, &out); err != nil {
		return nil
	}
	return out
}

func cloneSkillFileEntries(in []apitypes.SkillFileEntry) []apitypes.SkillFileEntry {
	if len(in) == 0 {
		return nil
	}
	out := make([]apitypes.SkillFileEntry, len(in))
	copy(out, in)
	return out
}

func cloneSkillAuditSummary(in apitypes.SkillAuditSummary) apitypes.SkillAuditSummary {
	cp := in
	if in.AcknowledgedAt != nil {
		t := in.AcknowledgedAt.UTC()
		cp.AcknowledgedAt = &t
	}
	if len(in.Findings) > 0 {
		cp.Findings = make([]apitypes.SkillAuditFinding, len(in.Findings))
		copy(cp.Findings, in.Findings)
	} else {
		cp.Findings = nil
	}
	return cp
}

func cloneSkillSettings(in apitypes.SkillSettings) apitypes.SkillSettings {
	cp := in
	if len(in.WorkspaceAgents) > 0 {
		cp.WorkspaceAgents = make(map[string][]string, len(in.WorkspaceAgents))
		for mid, list := range in.WorkspaceAgents {
			if list == nil {
				cp.WorkspaceAgents[mid] = []string{}
			} else {
				cp.WorkspaceAgents[mid] = append([]string{}, list...)
			}
		}
	} else {
		cp.WorkspaceAgents = nil
	}
	if len(in.ManagedClients) > 0 {
		cp.ManagedClients = make(map[string][]string, len(in.ManagedClients))
		for mid, list := range in.ManagedClients {
			cp.ManagedClients[mid] = cloneStringSlice(list)
		}
	} else {
		cp.ManagedClients = nil
	}
	cp.AgentDeployModes = cloneStringMap(in.AgentDeployModes)
	if len(in.CustomClients) > 0 {
		cp.CustomClients = make([]apitypes.SkillCustomClientConfig, len(in.CustomClients))
		copy(cp.CustomClients, in.CustomClients)
	} else {
		cp.CustomClients = nil
	}
	return cp
}

func cloneSkillRecord(in apitypes.SkillRecord) apitypes.SkillRecord {
	cp := in
	cp.AllowedTools = cloneStringSlice(in.AllowedTools)
	cp.Metadata = cloneStringMap(in.Metadata)
	cp.Extensions = cloneAnyMap(in.Extensions)
	cp.Tags = cloneStringSlice(in.Tags)
	cp.Files = cloneSkillFileEntries(in.Files)
	cp.Audit = cloneSkillAuditSummary(in.Audit)
	if in.LastCheckedAt != nil {
		t := in.LastCheckedAt.UTC()
		cp.LastCheckedAt = &t
	}
	return cp
}

func cloneSkillSource(in apitypes.SkillSource) apitypes.SkillSource {
	cp := in
	if in.LastSyncedAt != nil {
		t := in.LastSyncedAt.UTC()
		cp.LastSyncedAt = &t
	}
	return cp
}

func cloneSkillClientStatus(cl apitypes.SkillClientStatus) apitypes.SkillClientStatus {
	clCopy := cl
	clCopy.SharedWithClients = cloneStringSlice(cl.SharedWithClients)
	if len(cl.DeployedSkills) > 0 {
		clCopy.DeployedSkills = make([]apitypes.SkillDeployedItem, len(cl.DeployedSkills))
		for j, ds := range cl.DeployedSkills {
			dsCopy := ds
			if ds.UpdatedAt != nil {
				t := ds.UpdatedAt.UTC()
				dsCopy.UpdatedAt = &t
			}
			clCopy.DeployedSkills[j] = dsCopy
		}
	}
	return clCopy
}

func cloneSkillMachineStatus(in apitypes.SkillMachineStatus) apitypes.SkillMachineStatus {
	cp := in
	if in.LastSyncedAt != nil {
		t := in.LastSyncedAt.UTC()
		cp.LastSyncedAt = &t
	}
	cp.PendingBundles = cloneStringSlice(in.PendingBundles)
	if len(in.Clients) > 0 {
		cp.Clients = make([]apitypes.SkillClientStatus, len(in.Clients))
		for i, cl := range in.Clients {
			cp.Clients[i] = cloneSkillClientStatus(cl)
		}
	} else {
		cp.Clients = []apitypes.SkillClientStatus{}
	}
	if in.UniversalDir != nil {
		u := cloneSkillClientStatus(*in.UniversalDir)
		cp.UniversalDir = &u
	}
	if len(in.Conflicts) > 0 {
		cp.Conflicts = make([]apitypes.SkillConflict, len(in.Conflicts))
		copy(cp.Conflicts, in.Conflicts)
	} else {
		cp.Conflicts = []apitypes.SkillConflict{}
	}
	return cp
}

func sortSkillMachines(list []apitypes.SkillMachineStatus) {
	sort.Slice(list, func(i, j int) bool {
		if list[i].Online != list[j].Online {
			return list[i].Online
		}
		if list[i].MachineName != list[j].MachineName {
			return list[i].MachineName < list[j].MachineName
		}
		return list[i].MachineID < list[j].MachineID
	})
}

func boolToSQLiteInt(v bool) int {
	if v {
		return 1
	}
	return 0
}

// DBDir 返回当前 SQLite 主数据库文件所在目录（内存库返回空串），供归档内容寻址目录定位使用。
func (s *SQLiteStore) DBDir() string {
	if s == nil || s.db == nil {
		return ""
	}
	rows, err := s.db.Query(`PRAGMA database_list`)
	if err != nil {
		return ""
	}
	defer rows.Close()
	for rows.Next() {
		var seq int
		var name, file string
		if err := rows.Scan(&seq, &name, &file); err != nil {
			continue
		}
		if name == "main" {
			file = strings.TrimSpace(file)
			if file == "" || file == ":memory:" {
				return ""
			}
			return filepath.Dir(file)
		}
	}
	return ""
}

// migrateSkills 创建技能管理所需的 5 张核心 SQLite 表、索引及默认全局设置行。
func (s *SQLiteStore) migrateSkills() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS skill_settings (
  id                       INTEGER PRIMARY KEY CHECK (id = 1),
  config_version           INTEGER NOT NULL DEFAULT 1,
  online_discovery_enabled INTEGER NOT NULL DEFAULT 1,
  auto_check_updates       INTEGER NOT NULL DEFAULT 0,
  default_deploy_mode      TEXT NOT NULL DEFAULT 'auto',
  custom_clients_json      TEXT NOT NULL DEFAULT '[]',
  settings_json            TEXT NOT NULL,
  updated_at               TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS skill_records (
  id               TEXT PRIMARY KEY,
  slug             TEXT NOT NULL,
  name             TEXT NOT NULL,
  description      TEXT NOT NULL DEFAULT '',
  scope            TEXT NOT NULL DEFAULT 'global',
  machine_id       TEXT NOT NULL DEFAULT '',
  project_id       TEXT NOT NULL DEFAULT '',
  source_kind      TEXT NOT NULL DEFAULT '',
  bundle_sha256    TEXT NOT NULL DEFAULT '',
  tree_sha256      TEXT NOT NULL DEFAULT '',
  bundle_size      INTEGER NOT NULL DEFAULT 0,
  file_count       INTEGER NOT NULL DEFAULT 0,
  tags_json        TEXT NOT NULL DEFAULT '[]',
  audit_risk_level TEXT NOT NULL DEFAULT 'none',
  enabled          INTEGER NOT NULL DEFAULT 1,
  record_json      TEXT NOT NULL,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_skill_records_scope_slug
  ON skill_records(scope, machine_id, project_id, slug);
CREATE INDEX IF NOT EXISTS idx_skill_records_bundle_sha
  ON skill_records(bundle_sha256);

CREATE TABLE IF NOT EXISTS skill_assignments (
  id          TEXT PRIMARY KEY,
  skill_id    TEXT NOT NULL,
  machine_id  TEXT NOT NULL DEFAULT '',
  client_id   TEXT NOT NULL,
  target_key  TEXT NOT NULL DEFAULT '',
  scope       TEXT NOT NULL DEFAULT 'global',
  project_id  TEXT NOT NULL DEFAULT '',
  enabled     INTEGER NOT NULL DEFAULT 1,
  deploy_mode TEXT NOT NULL DEFAULT '',
  updated_at  TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_skill_assignments_key
  ON skill_assignments(skill_id, machine_id, client_id, target_key, scope, project_id);
CREATE INDEX IF NOT EXISTS idx_skill_assignments_skill
  ON skill_assignments(skill_id);
CREATE INDEX IF NOT EXISTS idx_skill_assignments_machine
  ON skill_assignments(machine_id);

CREATE TABLE IF NOT EXISTS skill_sources (
  id               TEXT PRIMARY KEY,
  name             TEXT NOT NULL,
  kind             TEXT NOT NULL DEFAULT 'private_git',
  repo_url         TEXT NOT NULL,
  auth_type        TEXT NOT NULL DEFAULT 'none',
  secret_name      TEXT NOT NULL DEFAULT '',
  enc_version      INTEGER NOT NULL DEFAULT 0,
  token_nonce      TEXT NOT NULL DEFAULT '',
  token_ciphertext TEXT NOT NULL DEFAULT '',
  enabled          INTEGER NOT NULL DEFAULT 1,
  source_json      TEXT NOT NULL,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS skill_machine_status (
  machine_id     TEXT PRIMARY KEY,
  sync_state     TEXT NOT NULL DEFAULT 'pending',
  config_version INTEGER NOT NULL DEFAULT 0,
  status_json    TEXT NOT NULL,
  updated_at     TEXT NOT NULL
);
`)
	if err != nil {
		return err
	}

	now := time.Now().UTC()
	def := apitypes.DefaultSkillSettings()
	def.ConfigVersion = 1
	def.UpdatedAt = now
	b, err := json.Marshal(def)
	if err != nil {
		return err
	}
	_, err = s.db.Exec(`
INSERT OR IGNORE INTO skill_settings(
  id, config_version, online_discovery_enabled, auto_check_updates,
  default_deploy_mode, custom_clients_json, settings_json, updated_at
) VALUES(1, 1, ?, ?, ?, '[]', ?, ?)`,
		boolToSQLiteInt(def.EnablePublicMarkets),
		boolToSQLiteInt(def.AutoCheckUpdates),
		def.DefaultDeployMode,
		string(b),
		formatSQLiteTime(now),
	)
	return err
}

func (s *SQLiteStore) readSkillSettingsDB(q sqlQueryer) (int64, apitypes.SkillSettings, time.Time, error) {
	var ver int64
	var rawJSON, updatedStr string
	err := q.QueryRow(`SELECT config_version, settings_json, updated_at FROM skill_settings WHERE id = 1`).
		Scan(&ver, &rawJSON, &updatedStr)
	if err == sql.ErrNoRows {
		def := apitypes.DefaultSkillSettings()
		def.ConfigVersion = 1
		return 1, def, time.Time{}, nil
	}
	if err != nil {
		return 0, apitypes.SkillSettings{}, time.Time{}, err
	}
	settings := apitypes.DefaultSkillSettings()
	if strings.TrimSpace(rawJSON) != "" {
		_ = json.Unmarshal([]byte(rawJSON), &settings)
	}
	updatedAt, _ := parseSQLiteTime(updatedStr)
	settings.ConfigVersion = ver
	if settings.UpdatedAt.IsZero() && !updatedAt.IsZero() {
		settings.UpdatedAt = updatedAt
	}
	return ver, settings, updatedAt, nil
}

func bumpSkillConfigVersionConn(ctx context.Context, conn *sql.Conn, now time.Time) (int64, error) {
	nowStr := formatSQLiteTime(now)
	if _, err := conn.ExecContext(ctx, `
UPDATE skill_settings SET config_version = config_version + 1, updated_at = ? WHERE id = 1`, nowStr); err != nil {
		return 0, err
	}
	var ver int64
	if err := conn.QueryRowContext(ctx, `SELECT config_version FROM skill_settings WHERE id = 1`).Scan(&ver); err != nil {
		return 0, err
	}
	return ver, nil
}

func readAllSkillRecordsDB(q sqlQueryer) ([]apitypes.SkillRecord, error) {
	rows, err := q.Query(`SELECT record_json, created_at, updated_at FROM skill_records ORDER BY slug ASC, id ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.SkillRecord, 0)
	for rows.Next() {
		var raw, createdStr, updStr string
		if err := rows.Scan(&raw, &createdStr, &updStr); err != nil {
			return nil, err
		}
		var rec apitypes.SkillRecord
		if err := json.Unmarshal([]byte(raw), &rec); err != nil {
			continue
		}
		if rec.CreatedAt.IsZero() {
			rec.CreatedAt, _ = parseSQLiteTime(createdStr)
		}
		if rec.UpdatedAt.IsZero() {
			rec.UpdatedAt, _ = parseSQLiteTime(updStr)
		}
		out = append(out, rec)
	}
	return out, rows.Err()
}

func readAllSkillAssignmentsDB(q sqlQueryer) ([]apitypes.SkillAssignment, error) {
	rows, err := q.Query(`
SELECT id, skill_id, machine_id, client_id, target_key, scope, project_id, enabled, deploy_mode, updated_at
FROM skill_assignments
ORDER BY skill_id ASC, machine_id ASC, client_id ASC, target_key ASC, scope ASC, project_id ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.SkillAssignment, 0)
	for rows.Next() {
		var a apitypes.SkillAssignment
		var enabled int
		var updStr string
		if err := rows.Scan(&a.ID, &a.SkillID, &a.MachineID, &a.ClientID, &a.TargetKey, &a.Scope, &a.ProjectID, &enabled, &a.DeployMode, &updStr); err != nil {
			return nil, err
		}
		a.Enabled = enabled != 0
		a.UpdatedAt, _ = parseSQLiteTime(updStr)
		out = append(out, a)
	}
	return out, rows.Err()
}

func readAllSkillSourcesDB(q sqlQueryer) ([]apitypes.SkillSource, error) {
	rows, err := q.Query(`SELECT source_json, created_at, updated_at FROM skill_sources ORDER BY name ASC, id ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]apitypes.SkillSource, 0)
	for rows.Next() {
		var raw, createdStr, updStr string
		if err := rows.Scan(&raw, &createdStr, &updStr); err != nil {
			return nil, err
		}
		var src apitypes.SkillSource
		if err := json.Unmarshal([]byte(raw), &src); err != nil {
			continue
		}
		if src.CreatedAt.IsZero() {
			src.CreatedAt, _ = parseSQLiteTime(createdStr)
		}
		if src.UpdatedAt.IsZero() {
			src.UpdatedAt, _ = parseSQLiteTime(updStr)
		}
		out = append(out, src)
	}
	return out, rows.Err()
}

func (s *SQLiteStore) GetSkillConfigVersion() int64 {
	ver, _, _, err := s.readSkillSettingsDB(s.rdb())
	if err != nil || ver <= 0 {
		return 1
	}
	return ver
}

func (s *SQLiteStore) GetSkillSettings() (apitypes.SkillSettings, error) {
	_, settings, _, err := s.readSkillSettingsDB(s.rdb())
	if err != nil {
		return apitypes.SkillSettings{}, err
	}
	return settings, nil
}

func (s *SQLiteStore) UpdateSkillSettings(in apitypes.SkillSettings) (apitypes.SkillSettings, int64, error) {
	norm, err := ValidateAndNormalizeSkillSettings(in)
	if err != nil {
		return apitypes.SkillSettings{}, 0, err
	}
	now := time.Now().UTC()
	nowStr := formatSQLiteTime(now)
	customJSON := "[]"
	if len(norm.CustomClients) > 0 {
		b, err := json.Marshal(norm.CustomClients)
		if err != nil {
			return apitypes.SkillSettings{}, 0, err
		}
		customJSON = string(b)
	}

	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		curVer, _, _, err := s.readSkillSettingsDB(sqlConnQueryer{ctx: ctx, conn: conn})
		if err != nil {
			return err
		}
		ver = curVer + 1
		norm.ConfigVersion = ver
		norm.UpdatedAt = now
		rawJSON, err := json.Marshal(norm)
		if err != nil {
			return err
		}
		_, err = conn.ExecContext(ctx, `
INSERT INTO skill_settings(
  id, config_version, online_discovery_enabled, auto_check_updates,
  default_deploy_mode, custom_clients_json, settings_json, updated_at
) VALUES(1, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  config_version = excluded.config_version,
  online_discovery_enabled = excluded.online_discovery_enabled,
  auto_check_updates = excluded.auto_check_updates,
  default_deploy_mode = excluded.default_deploy_mode,
  custom_clients_json = excluded.custom_clients_json,
  settings_json = excluded.settings_json,
  updated_at = excluded.updated_at`,
			ver,
			boolToSQLiteInt(norm.EnablePublicMarkets),
			boolToSQLiteInt(norm.AutoCheckUpdates),
			norm.DefaultDeployMode,
			customJSON,
			string(rawJSON),
			nowStr,
		)
		return err
	})
	if err != nil {
		return apitypes.SkillSettings{}, 0, err
	}
	return norm, ver, nil
}

func (s *SQLiteStore) GetSkillConfigSnapshot() (apitypes.SkillConfigSnapshot, error) {
	rdb := s.rdb()
	ver, settings, updatedAt, err := s.readSkillSettingsDB(rdb)
	if err != nil {
		return apitypes.SkillConfigSnapshot{}, err
	}
	records, err := readAllSkillRecordsDB(rdb)
	if err != nil {
		return apitypes.SkillConfigSnapshot{}, err
	}
	assignments, err := readAllSkillAssignmentsDB(rdb)
	if err != nil {
		return apitypes.SkillConfigSnapshot{}, err
	}
	sources, err := readAllSkillSourcesDB(rdb)
	if err != nil {
		return apitypes.SkillConfigSnapshot{}, err
	}
	machinesResp, err := s.ListSkillMachines()
	if err != nil {
		return apitypes.SkillConfigSnapshot{}, err
	}
	return apitypes.SkillConfigSnapshot{
		Version:     ver,
		Settings:    settings,
		Skills:      records,
		Assignments: assignments,
		Sources:     sources,
		Machines:    machinesResp.Machines,
		UpdatedAt:   updatedAt,
	}, nil
}

func (s *SQLiteStore) ListSkillRecords() ([]apitypes.SkillRecord, error) {
	return readAllSkillRecordsDB(s.rdb())
}

func (s *SQLiteStore) GetSkillRecord(id string) (apitypes.SkillRecord, error) {
	rid := strings.TrimSpace(id)
	if rid == "" {
		return apitypes.SkillRecord{}, skillInvalidErr("skill id required")
	}
	var raw, createdStr, updStr string
	err := s.rdb().QueryRow(`SELECT record_json, created_at, updated_at FROM skill_records WHERE id = ?`, rid).
		Scan(&raw, &createdStr, &updStr)
	if err == sql.ErrNoRows {
		return apitypes.SkillRecord{}, skillNotFoundErr("skill %q not found", rid)
	}
	if err != nil {
		return apitypes.SkillRecord{}, err
	}
	var rec apitypes.SkillRecord
	if err := json.Unmarshal([]byte(raw), &rec); err != nil {
		return apitypes.SkillRecord{}, err
	}
	if rec.CreatedAt.IsZero() {
		rec.CreatedAt, _ = parseSQLiteTime(createdStr)
	}
	if rec.UpdatedAt.IsZero() {
		rec.UpdatedAt, _ = parseSQLiteTime(updStr)
	}
	return rec, nil
}

func upsertSkillRecordConn(ctx context.Context, conn *sql.Conn, rec apitypes.SkillRecord, now time.Time) (apitypes.SkillRecord, bool, error) {
	// 检查同 (scope, machine_id, project_id, slug) 是否已被其他 ID 占用。
	var conflictID string
	err := conn.QueryRowContext(ctx, `
SELECT id FROM skill_records
WHERE scope = ? AND machine_id = ? AND project_id = ? AND slug = ?`,
		rec.Scope, rec.MachineID, rec.ProjectID, rec.Slug).Scan(&conflictID)
	if err == nil && conflictID != rec.ID {
		return apitypes.SkillRecord{}, false, skillConflictErr("skill slug %q already exists in scope %q (id=%s)", rec.Slug, rec.Scope, conflictID)
	}
	if err != nil && err != sql.ErrNoRows {
		return apitypes.SkillRecord{}, false, err
	}

	var prevCreatedStr string
	existed := false
	if qerr := conn.QueryRowContext(ctx, `SELECT created_at FROM skill_records WHERE id = ?`, rec.ID).Scan(&prevCreatedStr); qerr == nil {
		existed = true
		if t, perr := parseSQLiteTime(prevCreatedStr); perr == nil && !t.IsZero() {
			rec.CreatedAt = t
		}
	} else if qerr != sql.ErrNoRows {
		return apitypes.SkillRecord{}, false, qerr
	}
	if rec.CreatedAt.IsZero() {
		rec.CreatedAt = now
	}
	rec.UpdatedAt = now

	tagsJSON := "[]"
	if len(rec.Tags) > 0 {
		if tb, terr := json.Marshal(rec.Tags); terr == nil {
			tagsJSON = string(tb)
		}
	}
	recJSON, err := json.Marshal(rec)
	if err != nil {
		return apitypes.SkillRecord{}, false, err
	}
	_, err = conn.ExecContext(ctx, `
INSERT INTO skill_records(
  id, slug, name, description, scope, machine_id, project_id,
  source_kind, bundle_sha256, tree_sha256, bundle_size, file_count,
  tags_json, audit_risk_level, enabled, record_json, created_at, updated_at
) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  slug = excluded.slug,
  name = excluded.name,
  description = excluded.description,
  scope = excluded.scope,
  machine_id = excluded.machine_id,
  project_id = excluded.project_id,
  source_kind = excluded.source_kind,
  bundle_sha256 = excluded.bundle_sha256,
  tree_sha256 = excluded.tree_sha256,
  bundle_size = excluded.bundle_size,
  file_count = excluded.file_count,
  tags_json = excluded.tags_json,
  audit_risk_level = excluded.audit_risk_level,
  enabled = excluded.enabled,
  record_json = excluded.record_json,
  updated_at = excluded.updated_at`,
		rec.ID, rec.Slug, rec.Name, rec.Description, rec.Scope, rec.MachineID, rec.ProjectID,
		rec.Origin.Kind, rec.BundleSHA256, rec.TreeSHA256, rec.TotalBytes, rec.FileCount,
		tagsJSON, rec.Audit.RiskLevel, boolToSQLiteInt(rec.Enabled), string(recJSON),
		formatSQLiteTime(rec.CreatedAt), formatSQLiteTime(rec.UpdatedAt),
	)
	if err != nil {
		return apitypes.SkillRecord{}, false, err
	}
	return rec, existed, nil
}

func (s *SQLiteStore) UpsertSkillRecord(in apitypes.SkillRecord) (apitypes.SkillRecord, int64, error) {
	rec, err := ValidateAndNormalizeSkillRecord(in)
	if err != nil {
		return apitypes.SkillRecord{}, 0, err
	}
	now := time.Now().UTC()
	var saved apitypes.SkillRecord
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		var uerr error
		saved, _, uerr = upsertSkillRecordConn(ctx, conn, rec, now)
		if uerr != nil {
			return uerr
		}
		ver, uerr = bumpSkillConfigVersionConn(ctx, conn, now)
		return uerr
	})
	if err != nil {
		return apitypes.SkillRecord{}, 0, err
	}
	return saved, ver, nil
}

func (s *SQLiteStore) DeleteSkillRecord(id string) (int64, error) {
	rid := strings.TrimSpace(id)
	if rid == "" {
		return 0, skillInvalidErr("skill id required")
	}
	now := time.Now().UTC()
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `DELETE FROM skill_records WHERE id = ?`, rid)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return skillNotFoundErr("skill %q not found", rid)
		}
		if _, err := conn.ExecContext(ctx, `DELETE FROM skill_assignments WHERE skill_id = ?`, rid); err != nil {
			return err
		}
		ver, err = bumpSkillConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) ListSkillAssignments() ([]apitypes.SkillAssignment, error) {
	return readAllSkillAssignmentsDB(s.rdb())
}

func upsertSkillAssignmentConn(ctx context.Context, conn *sql.Conn, a apitypes.SkillAssignment, now time.Time) (apitypes.SkillAssignment, error) {
	clearOverrides := a.MachineID == "" && a.ClearMachineOverrides
	a.ClearMachineOverrides = false
	if clearOverrides {
		if _, err := conn.ExecContext(ctx, `
DELETE FROM skill_assignments
WHERE skill_id = ? AND machine_id != '' AND client_id = ? AND target_key = ? AND scope = ? AND project_id = ?`,
			a.SkillID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID,
		); err != nil {
			return apitypes.SkillAssignment{}, err
		}
	}
	var existingID string
	err := conn.QueryRowContext(ctx, `
SELECT id FROM skill_assignments
WHERE skill_id = ? AND machine_id = ? AND client_id = ? AND target_key = ? AND scope = ? AND project_id = ?`,
		a.SkillID, a.MachineID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID).Scan(&existingID)
	if err == nil && existingID != "" {
		a.ID = existingID
	} else if err != nil && err != sql.ErrNoRows {
		return apitypes.SkillAssignment{}, err
	}
	a.UpdatedAt = now
	_, err = conn.ExecContext(ctx, `
INSERT INTO skill_assignments(
  id, skill_id, machine_id, client_id, target_key, scope, project_id, enabled, deploy_mode, updated_at
) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  skill_id = excluded.skill_id,
  machine_id = excluded.machine_id,
  client_id = excluded.client_id,
  target_key = excluded.target_key,
  scope = excluded.scope,
  project_id = excluded.project_id,
  enabled = excluded.enabled,
  deploy_mode = excluded.deploy_mode,
  updated_at = excluded.updated_at`,
		a.ID, a.SkillID, a.MachineID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID,
		boolToSQLiteInt(a.Enabled), a.DeployMode, formatSQLiteTime(now),
	)
	if err != nil {
		return apitypes.SkillAssignment{}, err
	}
	return a, nil
}

func (s *SQLiteStore) UpsertSkillAssignment(in apitypes.SkillAssignment) (apitypes.SkillAssignment, int64, error) {
	a, err := ValidateAndNormalizeSkillAssignment(in)
	if err != nil {
		return apitypes.SkillAssignment{}, 0, err
	}
	now := time.Now().UTC()
	var saved apitypes.SkillAssignment
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		var uerr error
		saved, uerr = upsertSkillAssignmentConn(ctx, conn, a, now)
		if uerr != nil {
			return uerr
		}
		ver, uerr = bumpSkillConfigVersionConn(ctx, conn, now)
		return uerr
	})
	if err != nil {
		return apitypes.SkillAssignment{}, 0, err
	}
	return saved, ver, nil
}

func (s *SQLiteStore) BatchUpsertSkillAssignments(items []apitypes.SkillAssignment) (int64, error) {
	if len(items) == 0 {
		return s.GetSkillConfigVersion(), nil
	}
	normItems := make([]apitypes.SkillAssignment, 0, len(items))
	for _, raw := range items {
		a, err := ValidateAndNormalizeSkillAssignment(raw)
		if err != nil {
			return 0, err
		}
		normItems = append(normItems, a)
	}
	now := time.Now().UTC()
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		for _, a := range normItems {
			if _, err := upsertSkillAssignmentConn(ctx, conn, a, now); err != nil {
				return err
			}
		}
		var err error
		ver, err = bumpSkillConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) DeleteSkillAssignment(id string) (int64, error) {
	aid := strings.TrimSpace(id)
	if aid == "" {
		return 0, skillInvalidErr("assignment id required")
	}
	now := time.Now().UTC()
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `DELETE FROM skill_assignments WHERE id = ?`, aid)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return skillNotFoundErr("assignment %q not found", aid)
		}
		ver, err = bumpSkillConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) DeleteSkillAssignmentByKey(skillID, machineID, clientID, targetKey, scope, projectID string) (int64, error) {
	norm, err := ValidateAndNormalizeSkillAssignment(apitypes.SkillAssignment{
		SkillID:   skillID,
		MachineID: machineID,
		ClientID:  clientID,
		TargetKey: targetKey,
		Scope:     scope,
		ProjectID: projectID,
	})
	if err != nil {
		return 0, err
	}
	now := time.Now().UTC()
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `
DELETE FROM skill_assignments
WHERE skill_id = ? AND machine_id = ? AND client_id = ? AND target_key = ? AND scope = ? AND project_id = ?`,
			norm.SkillID, norm.MachineID, norm.ClientID, norm.TargetKey, norm.Scope, norm.ProjectID)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return skillNotFoundErr("assignment not found")
		}
		ver, err = bumpSkillConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

func (s *SQLiteStore) ListSkillSources() ([]apitypes.SkillSource, error) {
	return readAllSkillSourcesDB(s.rdb())
}

func (s *SQLiteStore) GetSkillSource(id string) (apitypes.SkillSource, error) {
	sid := strings.ToLower(strings.TrimSpace(id))
	if sid == "" {
		return apitypes.SkillSource{}, skillInvalidErr("source id required")
	}
	var raw, createdStr, updStr string
	err := s.rdb().QueryRow(`SELECT source_json, created_at, updated_at FROM skill_sources WHERE id = ?`, sid).
		Scan(&raw, &createdStr, &updStr)
	if err == sql.ErrNoRows {
		return apitypes.SkillSource{}, skillNotFoundErr("skill source %q not found", sid)
	}
	if err != nil {
		return apitypes.SkillSource{}, err
	}
	var src apitypes.SkillSource
	if err := json.Unmarshal([]byte(raw), &src); err != nil {
		return apitypes.SkillSource{}, err
	}
	if src.CreatedAt.IsZero() {
		src.CreatedAt, _ = parseSQLiteTime(createdStr)
	}
	if src.UpdatedAt.IsZero() {
		src.UpdatedAt, _ = parseSQLiteTime(updStr)
	}
	return src, nil
}

func (s *SQLiteStore) UpsertSkillSource(in apitypes.SkillSource, secretToken *string) (apitypes.SkillSource, int64, error) {
	src, err := ValidateAndNormalizeSkillSource(in)
	if err != nil {
		return apitypes.SkillSource{}, 0, err
	}

	var encVersion int
	var tokenNonce, tokenCiphertext string
	updateToken := secretToken != nil
	if updateToken {
		tokVal := strings.TrimSpace(*secretToken)
		if tokVal != "" {
			if src.AuthType == apitypes.SkillSourceAuthNone {
				src.AuthType = apitypes.SkillSourceAuthToken
			}
			masterKey, kerr := s.getMCPMasterKey()
			if kerr != nil {
				return apitypes.SkillSource{}, 0, kerr
			}
			nonce, ct, eerr := EncryptMCPSecret(masterKey, skillSourceTokenAAD(src.ID), tokVal)
			if eerr != nil {
				return apitypes.SkillSource{}, 0, eerr
			}
			encVersion = mcpEncVersionV1
			tokenNonce = nonce
			tokenCiphertext = ct
		}
	}

	now := time.Now().UTC()
	var ver int64
	err = s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		var prevCreatedStr string
		var prevEncVer int
		var prevNonce, prevCT string
		if qerr := conn.QueryRowContext(ctx, `
SELECT created_at, enc_version, token_nonce, token_ciphertext FROM skill_sources WHERE id = ?`, src.ID).
			Scan(&prevCreatedStr, &prevEncVer, &prevNonce, &prevCT); qerr == nil {
			if t, perr := parseSQLiteTime(prevCreatedStr); perr == nil && !t.IsZero() {
				src.CreatedAt = t
			}
			if !updateToken {
				encVersion = prevEncVer
				tokenNonce = prevNonce
				tokenCiphertext = prevCT
			}
		} else if qerr != sql.ErrNoRows {
			return qerr
		}
		if src.CreatedAt.IsZero() {
			src.CreatedAt = now
		}
		src.UpdatedAt = now
		rawJSON, merr := json.Marshal(src)
		if merr != nil {
			return merr
		}
		if _, err := conn.ExecContext(ctx, `
INSERT INTO skill_sources(
  id, name, kind, repo_url, auth_type, secret_name,
  enc_version, token_nonce, token_ciphertext, enabled, source_json, created_at, updated_at
) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  name = excluded.name,
  kind = excluded.kind,
  repo_url = excluded.repo_url,
  auth_type = excluded.auth_type,
  secret_name = excluded.secret_name,
  enc_version = excluded.enc_version,
  token_nonce = excluded.token_nonce,
  token_ciphertext = excluded.token_ciphertext,
  enabled = excluded.enabled,
  source_json = excluded.source_json,
  updated_at = excluded.updated_at`,
			src.ID, src.Name, src.Kind, src.RepoURL, src.AuthType, src.SecretName,
			encVersion, tokenNonce, tokenCiphertext, boolToSQLiteInt(src.Enabled),
			string(rawJSON), formatSQLiteTime(src.CreatedAt), formatSQLiteTime(src.UpdatedAt),
		); err != nil {
			return err
		}
		ver, err = bumpSkillConfigVersionConn(ctx, conn, now)
		return err
	})
	if err != nil {
		return apitypes.SkillSource{}, 0, err
	}
	return src, ver, nil
}

func (s *SQLiteStore) DeleteSkillSource(id string) (int64, error) {
	sid := strings.ToLower(strings.TrimSpace(id))
	if sid == "" {
		return 0, skillInvalidErr("source id required")
	}
	now := time.Now().UTC()
	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `DELETE FROM skill_sources WHERE id = ?`, sid)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return skillNotFoundErr("skill source %q not found", sid)
		}
		ver, err = bumpSkillConfigVersionConn(ctx, conn, now)
		return err
	})
	return ver, err
}

// ResolveSkillSourceToken 解密指定私有源的访问凭证（优先源内加密令牌，其次回落至 MCP 中心加密密钥库）。
func (s *SQLiteStore) ResolveSkillSourceToken(sourceID, machineID string) (string, error) {
	sid := strings.ToLower(strings.TrimSpace(sourceID))
	if sid == "" {
		return "", nil
	}
	var secretName, nonce, ct string
	err := s.rdb().QueryRow(`
SELECT secret_name, token_nonce, token_ciphertext FROM skill_sources WHERE id = ?`, sid).
		Scan(&secretName, &nonce, &ct)
	if err == sql.ErrNoRows {
		return "", skillNotFoundErr("skill source %q not found", sid)
	}
	if err != nil {
		return "", err
	}
	if nonce != "" && ct != "" {
		key, kerr := s.getMCPMasterKey()
		if kerr != nil {
			return "", kerr
		}
		return DecryptMCPSecret(key, skillSourceTokenAAD(sid), nonce, ct)
	}
	secretName = strings.TrimSpace(secretName)
	if secretName == "" {
		return "", nil
	}
	return s.resolveMCPSecretByNameDB(s.rdb(), secretName, strings.TrimSpace(machineID))
}

func (s *SQLiteStore) resolveMCPSecretByNameDB(q sqlQueryer, name, machineID string) (string, error) {
	scopes := []string{apitypes.MCPScopeGlobal}
	if machineID != "" {
		scopes = []string{"machine:" + machineID, apitypes.MCPScopeGlobal}
	}
	for _, sc := range scopes {
		var nonce, ct string
		err := q.QueryRow(`SELECT nonce, ciphertext FROM mcp_secrets WHERE scope = ? AND name = ?`, sc, name).
			Scan(&nonce, &ct)
		if err == sql.ErrNoRows {
			continue
		}
		if err != nil {
			return "", err
		}
		key, kerr := s.getMCPMasterKey()
		if kerr != nil {
			return "", kerr
		}
		return DecryptMCPSecret(key, mcpSecretAAD(sc, name), nonce, ct)
	}
	return "", nil
}

// BuildSkillSyncEnvelope 为已鉴权监测端组装技能同步信封（含按设备裁剪的技能、分配、逻辑项目根映射与私有源解密凭证）。
func (s *SQLiteStore) BuildSkillSyncEnvelope(machineID string) (apitypes.SkillConfigSyncEnvelope, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.SkillConfigSyncEnvelope{}, skillInvalidErr("machine_id required")
	}

	q := s.rdb()
	ver, settings, _, err := s.readSkillSettingsDB(q)
	if err != nil {
		return apitypes.SkillConfigSyncEnvelope{}, err
	}
	allRecords, err := readAllSkillRecordsDB(q)
	if err != nil {
		return apitypes.SkillConfigSyncEnvelope{}, err
	}
	records := make([]apitypes.SkillRecord, 0, len(allRecords))
	for _, rec := range allRecords {
		if rec.Scope == apitypes.SkillScopeDeviceLocal && rec.MachineID != mid {
			continue
		}
		records = append(records, rec)
	}

	allAssignments, err := readAllSkillAssignmentsDB(q)
	if err != nil {
		return apitypes.SkillConfigSyncEnvelope{}, err
	}
	assignments := make([]apitypes.SkillAssignment, 0, len(allAssignments))
	for _, a := range allAssignments {
		if a.MachineID != "" && a.MachineID != "*" && a.MachineID != mid {
			continue
		}
		assignments = append(assignments, a)
	}

	// 读取私有源并按需解密绑定凭证（机级 MCP 密钥覆盖全局）。
	srcRows, err := q.Query(`
SELECT id, secret_name, token_nonce, token_ciphertext, source_json, created_at, updated_at
FROM skill_sources ORDER BY name ASC, id ASC`)
	if err != nil {
		return apitypes.SkillConfigSyncEnvelope{}, err
	}
	defer srcRows.Close()

	sources := make([]apitypes.SkillSource, 0)
	resolvedSecrets := make(map[string]string)
	var masterKey []byte
	ensureKey := func() ([]byte, error) {
		if len(masterKey) == 32 {
			return masterKey, nil
		}
		var kerr error
		masterKey, kerr = s.getMCPMasterKey()
		return masterKey, kerr
	}

	secretNamesNeeded := make(map[string]struct{})
	for srcRows.Next() {
		var sid, secretName, nonce, ct, rawJSON, createdStr, updStr string
		if err := srcRows.Scan(&sid, &secretName, &nonce, &ct, &rawJSON, &createdStr, &updStr); err != nil {
			return apitypes.SkillConfigSyncEnvelope{}, err
		}
		var src apitypes.SkillSource
		if err := json.Unmarshal([]byte(rawJSON), &src); err != nil {
			continue
		}
		if src.CreatedAt.IsZero() {
			src.CreatedAt, _ = parseSQLiteTime(createdStr)
		}
		if src.UpdatedAt.IsZero() {
			src.UpdatedAt, _ = parseSQLiteTime(updStr)
		}
		sources = append(sources, src)

		if !src.Enabled {
			continue
		}
		if nonce != "" && ct != "" {
			key, kerr := ensureKey()
			if kerr != nil {
				return apitypes.SkillConfigSyncEnvelope{}, kerr
			}
			plain, derr := DecryptMCPSecret(key, skillSourceTokenAAD(sid), nonce, ct)
			if derr != nil {
				return apitypes.SkillConfigSyncEnvelope{}, derr
			}
			resolvedSecrets["skill_source:"+sid] = plain
			if secretName != "" {
				resolvedSecrets[secretName] = plain
			}
		} else if secretName != "" {
			secretNamesNeeded[secretName] = struct{}{}
		}
	}
	if err := srcRows.Err(); err != nil {
		_ = srcRows.Close()
		return apitypes.SkillConfigSyncEnvelope{}, err
	}
	_ = srcRows.Close()

	if len(secretNamesNeeded) > 0 {
		machineScope := "machine:" + mid
		mRows, err := q.Query(`
SELECT scope, name, nonce, ciphertext
FROM mcp_secrets
WHERE scope = ? OR scope = ?
ORDER BY CASE WHEN scope = ? THEN 0 ELSE 1 END, name ASC`,
			apitypes.MCPScopeGlobal, machineScope, apitypes.MCPScopeGlobal)
		if err != nil {
			return apitypes.SkillConfigSyncEnvelope{}, err
		}
		defer mRows.Close()
		for mRows.Next() {
			var sc, name, nonce, ct string
			if err := mRows.Scan(&sc, &name, &nonce, &ct); err != nil {
				return apitypes.SkillConfigSyncEnvelope{}, err
			}
			if _, needed := secretNamesNeeded[name]; !needed {
				continue
			}
			key, kerr := ensureKey()
			if kerr != nil {
				return apitypes.SkillConfigSyncEnvelope{}, kerr
			}
			plain, derr := DecryptMCPSecret(key, mcpSecretAAD(sc, name), nonce, ct)
			if derr != nil {
				return apitypes.SkillConfigSyncEnvelope{}, derr
			}
			resolvedSecrets[name] = plain
		}
		if err := mRows.Err(); err != nil {
			_ = mRows.Close()
			return apitypes.SkillConfigSyncEnvelope{}, err
		}
		_ = mRows.Close()
	}
	if len(resolvedSecrets) == 0 {
		resolvedSecrets = nil
	}

	// 复用现有逻辑项目根目录映射（mcp_device_overrides.project_roots）。
	var projectRoots map[string]string
	if ov, ok, oerr := readMCPDeviceOverride(q, mid); oerr == nil && ok && len(ov.ProjectRoots) > 0 {
		projectRoots = cloneStringMap(ov.ProjectRoots)
	}

	env := apitypes.SkillConfigSyncEnvelope{
		Version:         ver,
		MachineID:       mid,
		GeneratedAt:     time.Now().UTC(),
		Settings:        settings,
		Skills:          records,
		Assignments:     assignments,
		Sources:         sources,
		ProjectRoots:    projectRoots,
		ResolvedSecrets: resolvedSecrets,
	}
	env.ConfigHash = ComputeSkillConfigHash(env)
	return env, nil
}

// CommitSkillImport 逐项独立提交本机扫描去重后的技能记录及初始代理分配矩阵：
// 单条冲突或校验失败仅通过 SAVEPOINT 回滚该条并记录明细，绝不阻断后续技能继续入库。
func (s *SQLiteStore) CommitSkillImport(req apitypes.SkillImportCommitRequest) (apitypes.SkillImportCommitResponse, error) {
	mid := strings.TrimSpace(req.MachineID)
	type preparedItem struct {
		resultIdx   int
		candidateID string
		record      apitypes.SkillRecord
		assignments []apitypes.SkillAssignment
		overwrite   bool
		warnings    []string
	}

	now := time.Now().UTC()
	res := apitypes.SkillImportCommitResponse{
		OK:    true,
		Items: make([]apitypes.SkillImportItemResult, len(req.Items)),
	}
	prepared := make([]preparedItem, 0, len(req.Items))

	for i, raw := range req.Items {
		rec := raw.Record
		if rec.BundleSHA256 == "" && strings.TrimSpace(raw.BundleSHA256) != "" {
			rec.BundleSHA256 = raw.BundleSHA256
		}
		if rec.Scope == apitypes.SkillScopeDeviceLocal && rec.MachineID == "" {
			rec.MachineID = mid
		}
		if rec.Origin.Kind == "" {
			rec.Origin.Kind = apitypes.SkillSourceKindScanImport
		}
		normRec, err := ValidateAndNormalizeSkillRecord(rec)
		if err != nil {
			slug := strings.TrimSpace(raw.Record.Slug)
			res.Failed++
			res.Skipped++
			msg := fmt.Sprintf("skill %q validation failed: %v", slug, err)
			res.Warnings = append(res.Warnings, msg)
			res.Items[i] = apitypes.SkillImportItemResult{
				CandidateID: raw.CandidateID,
				Slug:        slug,
				Scope:       strings.TrimSpace(raw.Record.Scope),
				Status:      apitypes.SkillImportItemStatusFailed,
				Reason:      err.Error(),
			}
			continue
		}
		var itemWarnings []string
		normAsgs := make([]apitypes.SkillAssignment, 0, len(raw.Assignments))
		for _, a := range raw.Assignments {
			if strings.TrimSpace(a.SkillID) == "" {
				a.SkillID = normRec.ID
			}
			switch normRec.Scope {
			case apitypes.SkillScopeDeviceLocal:
				if m := strings.TrimSpace(a.MachineID); m == "" || m == "*" {
					a.MachineID = normRec.MachineID
				}
			case apitypes.SkillScopeGlobal, apitypes.SkillScopeProject:
				// 兼容旧版监测端扫描导入时为全局/项目技能误填导入机 machine_id，统一归一为通配规则。
				if mid != "" && strings.TrimSpace(a.MachineID) == mid {
					a.MachineID = ""
				}
			}
			normA, aerr := ValidateAndNormalizeSkillAssignment(a)
			if aerr != nil {
				w := fmt.Sprintf("跳过 %s 的代理分配（%s）：%v", normRec.Slug, a.ClientID, aerr)
				itemWarnings = append(itemWarnings, w)
				res.Warnings = append(res.Warnings, w)
				continue
			}
			normAsgs = append(normAsgs, normA)
		}
		prepared = append(prepared, preparedItem{
			resultIdx:   i,
			candidateID: raw.CandidateID,
			record:      normRec,
			assignments: normAsgs,
			overwrite:   raw.Overwrite,
			warnings:    itemWarnings,
		})
	}

	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		mutated := false
		for _, item := range prepared {
			if _, serr := conn.ExecContext(ctx, `SAVEPOINT sp_import_item`); serr != nil {
				return serr
			}
			rollbackItem := func() {
				_, _ = conn.ExecContext(ctx, `ROLLBACK TO SAVEPOINT sp_import_item`)
				_, _ = conn.ExecContext(ctx, `RELEASE SAVEPOINT sp_import_item`)
			}

			// 优先按逻辑唯一键 (scope, machine_id, project_id, slug) 查找；避免跨作用域 ID 误撞。
			var existingID string
			qerr := conn.QueryRowContext(ctx, `
SELECT id FROM skill_records
WHERE scope = ? AND machine_id = ? AND project_id = ? AND slug = ?`,
				item.record.Scope, item.record.MachineID, item.record.ProjectID, item.record.Slug).Scan(&existingID)
			if qerr == sql.ErrNoRows {
				// 兜底按 ID 查询，但仅当同作用域才视为同一条记录；跨作用域 ID 碰撞时重新派生作用域安全 ID。
				var exScope, exMid, exProj string
				idErr := conn.QueryRowContext(ctx, `SELECT id, scope, machine_id, project_id FROM skill_records WHERE id = ?`, item.record.ID).Scan(&existingID, &exScope, &exMid, &exProj)
				if idErr == nil {
					if exScope != item.record.Scope || exMid != item.record.MachineID || exProj != item.record.ProjectID {
						existingID = ""
						item.record.ID = DefaultSkillRecordID(item.record.Scope, item.record.MachineID, item.record.ProjectID, item.record.Slug)
					}
					qerr = nil
				} else if idErr == sql.ErrNoRows {
					qerr = sql.ErrNoRows
				} else {
					qerr = idErr
				}
			}
			if qerr != nil && qerr != sql.ErrNoRows {
				rollbackItem()
				res.Failed++
				res.Skipped++
				msg := fmt.Sprintf("skill %s (%s) lookup failed: %v", item.record.Slug, item.record.Scope, qerr)
				res.Warnings = append(res.Warnings, msg)
				res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
					CandidateID: item.candidateID,
					Slug:        item.record.Slug,
					Scope:       item.record.Scope,
					Status:      apitypes.SkillImportItemStatusFailed,
					Reason:      qerr.Error(),
					Warnings:    item.warnings,
				}
				continue
			}

			exists := qerr == nil && existingID != ""
			if exists && !item.overwrite {
				_, _ = conn.ExecContext(ctx, `RELEASE SAVEPOINT sp_import_item`)
				res.Skipped++
				res.Conflict++
				reason := fmt.Sprintf("中心库已存在同名技能 %s（%s），已按策略跳过", item.record.Slug, item.record.Scope)
				res.Warnings = append(res.Warnings, reason)
				res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
					CandidateID: item.candidateID,
					Slug:        item.record.Slug,
					SkillID:     existingID,
					Scope:       item.record.Scope,
					Status:      apitypes.SkillImportItemStatusConflict,
					Reason:      reason,
					Warnings:    item.warnings,
				}
				continue
			}
			if exists && existingID != item.record.ID {
				item.record.ID = existingID
			}

			saved, wasUpdate, uerr := upsertSkillRecordConn(ctx, conn, item.record, now)
			if uerr != nil {
				rollbackItem()
				status := apitypes.SkillImportItemStatusFailed
				if errors.Is(uerr, ErrSkillConflict) {
					status = apitypes.SkillImportItemStatusConflict
					res.Conflict++
				} else {
					res.Failed++
				}
				res.Skipped++
				msg := fmt.Sprintf("skill %s (%s): %v", item.record.Slug, item.record.Scope, uerr)
				res.Warnings = append(res.Warnings, msg)
				res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
					CandidateID: item.candidateID,
					Slug:        item.record.Slug,
					Scope:       item.record.Scope,
					Status:      status,
					Reason:      uerr.Error(),
					Warnings:    item.warnings,
				}
				continue
			}

			assignFailed := false
			for _, a := range item.assignments {
				a.SkillID = saved.ID
				a.ID = deterministicSkillAssignmentID(a.SkillID, a.MachineID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID)
				if _, aerr := upsertSkillAssignmentConn(ctx, conn, a, now); aerr != nil {
					rollbackItem()
					assignFailed = true
					res.Failed++
					res.Skipped++
					msg := fmt.Sprintf("skill %s assignment (%s) failed: %v", item.record.Slug, a.ClientID, aerr)
					res.Warnings = append(res.Warnings, msg)
					res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
						CandidateID: item.candidateID,
						Slug:        item.record.Slug,
						Scope:       item.record.Scope,
						Status:      apitypes.SkillImportItemStatusFailed,
						Reason:      aerr.Error(),
						Warnings:    item.warnings,
					}
					break
				}
			}
			if assignFailed {
				continue
			}

			if _, rerr := conn.ExecContext(ctx, `RELEASE SAVEPOINT sp_import_item`); rerr != nil {
				return rerr
			}

			itemStatus := apitypes.SkillImportItemStatusCreated
			if wasUpdate {
				res.Updated++
				itemStatus = apitypes.SkillImportItemStatusUpdated
			} else {
				res.Created++
			}
			res.ImportedIDs = append(res.ImportedIDs, saved.ID)
			res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
				CandidateID: item.candidateID,
				Slug:        saved.Slug,
				SkillID:     saved.ID,
				Scope:       saved.Scope,
				Status:      itemStatus,
				Warnings:    item.warnings,
			}
			mutated = true
		}

		if mutated {
			ver, err := bumpSkillConfigVersionConn(ctx, conn, now)
			if err != nil {
				return err
			}
			res.ConfigVersion = ver
		} else {
			ver, _, _, err := s.readSkillSettingsDB(sqlConnQueryer{ctx: ctx, conn: conn})
			if err != nil {
				return err
			}
			res.ConfigVersion = ver
		}
		return nil
	})
	if err != nil {
		return apitypes.SkillImportCommitResponse{}, err
	}
	return res, nil
}

// ApplySkillReport 持久化单台监测端上报的技能同步与扫描状态快照，并返回服务端最新配置版本号。
func (s *SQLiteStore) ApplySkillReport(req apitypes.SkillReportRequest) (int64, error) {
	mid := strings.TrimSpace(req.MachineID)
	if mid == "" {
		mid = strings.TrimSpace(req.Status.MachineID)
	}
	if mid == "" {
		return 0, skillInvalidErr("machine_id required")
	}
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	} else {
		now = now.UTC()
	}
	nowStr := formatSQLiteTime(now)

	status := cloneSkillMachineStatus(req.Status)
	status.MachineID = mid
	if strings.TrimSpace(status.MachineName) == "" {
		status.MachineName = strings.TrimSpace(req.MachineName)
	}
	if strings.TrimSpace(status.Platform) == "" {
		status.Platform = strings.TrimSpace(req.Platform)
	}
	status.Online = true
	if status.UpdatedAt.IsZero() {
		status.UpdatedAt = now
	}
	if status.ConflictCount == 0 && len(status.Conflicts) > 0 {
		status.ConflictCount = len(status.Conflicts)
	}
	if strings.TrimSpace(status.SyncState) == "" {
		if status.ConflictCount > 0 {
			status.SyncState = apitypes.SkillSyncStateConflict
		} else if status.LastError != "" {
			status.SyncState = apitypes.SkillSyncStateError
		} else {
			status.SyncState = apitypes.SkillSyncStateSynced
		}
	}

	var ver int64
	err := s.withImmediateTx(func(ctx context.Context, conn *sql.Conn) error {
		mName := strings.TrimSpace(status.MachineName)
		plat := strings.TrimSpace(status.Platform)
		if plat == "" {
			plat = "linux"
		}
		var prevName string
		var nameLocked int
		if qerr := conn.QueryRowContext(ctx, `SELECT machine_name, name_locked FROM machines WHERE machine_id = ?`, mid).
			Scan(&prevName, &nameLocked); qerr == nil {
			if nameLocked == 1 && prevName != "" {
				mName = prevName
			} else if mName == "" {
				mName = prevName
			}
			_, _ = conn.ExecContext(ctx, `UPDATE machines SET last_seen_at = ?, online = 1 WHERE machine_id = ?`, nowStr, mid)
		} else {
			if mName == "" {
				mName = mid
			}
			_, _ = conn.ExecContext(ctx, `
INSERT INTO machines(machine_id, machine_name, platform, online, last_seen_at)
VALUES(?, ?, ?, 1, ?)
ON CONFLICT(machine_id) DO UPDATE SET last_seen_at = excluded.last_seen_at, online = 1`, mid, mName, plat, nowStr)
		}
		status.MachineName = mName
		status.Platform = plat
		statusBytes, err := json.Marshal(status)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx, `
INSERT INTO skill_machine_status(machine_id, sync_state, config_version, status_json, updated_at)
VALUES(?, ?, ?, ?, ?)
ON CONFLICT(machine_id) DO UPDATE SET
  sync_state = excluded.sync_state,
  config_version = excluded.config_version,
  status_json = excluded.status_json,
  updated_at = excluded.updated_at`,
			mid, status.SyncState, status.ConfigVersion, string(statusBytes), nowStr); err != nil {
			return err
		}
		ver, _, _, err = s.readSkillSettingsDB(sqlConnQueryer{ctx: ctx, conn: conn})
		return err
	})
	if err != nil {
		return 0, err
	}
	return ver, nil
}

// deleteSkillMachineDataTx 在删除设备事务中级联清理该设备的技能状态、分配与设备专属技能记录。
func deleteSkillMachineDataTx(tx *sql.Tx, machineID string) error {
	stmts := []string{
		`DELETE FROM skill_machine_status WHERE machine_id=?`,
		`DELETE FROM skill_assignments WHERE machine_id=?`,
		`DELETE FROM skill_records WHERE machine_id=?`,
	}
	for _, stmt := range stmts {
		if _, err := tx.Exec(stmt, machineID); err != nil {
			return err
		}
	}
	return nil
}

func (s *SQLiteStore) ListSkillMachines() (apitypes.SkillMachinesOverviewResponse, error) {
	rdb := s.rdb()
	ver, _, _, err := s.readSkillSettingsDB(rdb)
	if err != nil {
		return apitypes.SkillMachinesOverviewResponse{}, err
	}

	byID := make(map[string]*apitypes.SkillMachineStatus)
	mRows, err := rdb.Query(`SELECT machine_id, machine_name, platform, online FROM machines`)
	if err != nil {
		return apitypes.SkillMachinesOverviewResponse{}, err
	}
	for mRows.Next() {
		var mid, name, plat string
		var online int
		if err := mRows.Scan(&mid, &name, &plat, &online); err != nil {
			continue
		}
		byID[mid] = &apitypes.SkillMachineStatus{
			MachineID:   mid,
			MachineName: firstNonEmptyStrStore(name, mid),
			Platform:    plat,
			Online:      online == 1,
			SyncState:   apitypes.SkillSyncStatePending,
			Clients:     []apitypes.SkillClientStatus{},
			Conflicts:   []apitypes.SkillConflict{},
		}
	}
	_ = mRows.Close()

	sRows, err := rdb.Query(`SELECT machine_id, status_json, updated_at FROM skill_machine_status`)
	if err != nil {
		return apitypes.SkillMachinesOverviewResponse{}, err
	}
	for sRows.Next() {
		var mid, raw, updStr string
		if err := sRows.Scan(&mid, &raw, &updStr); err != nil {
			continue
		}
		base, ok := byID[mid]
		if !ok {
			// 已从设备表删除的设备不再从残留技能状态中复活
			continue
		}
		var st apitypes.SkillMachineStatus
		if json.Unmarshal([]byte(raw), &st) != nil {
			continue
		}
		st = cloneSkillMachineStatus(st)
		st.MachineID = mid
		if st.UpdatedAt.IsZero() {
			st.UpdatedAt, _ = parseSQLiteTime(updStr)
		}
		st.MachineName = firstNonEmptyStrStore(base.MachineName, st.MachineName, mid)
		st.Platform = firstNonEmptyStrStore(base.Platform, st.Platform)
		st.Online = base.Online
		byID[mid] = &st
	}
	_ = sRows.Close()

	out := make([]apitypes.SkillMachineStatus, 0, len(byID))
	for _, st := range byID {
		out = append(out, *st)
	}
	sortSkillMachines(out)
	return apitypes.SkillMachinesOverviewResponse{
		ConfigVersion: ver,
		Machines:      out,
	}, nil
}

func (s *SQLiteStore) GetSkillMachineStatus(machineID string) (apitypes.SkillMachineStatus, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.SkillMachineStatus{}, skillInvalidErr("machine_id required")
	}
	rdb := s.rdb()
	var name, plat string
	var online int
	foundMachine := false
	if qerr := rdb.QueryRow(`SELECT machine_name, platform, online FROM machines WHERE machine_id = ?`, mid).
		Scan(&name, &plat, &online); qerr == nil {
		foundMachine = true
	} else if qerr != sql.ErrNoRows {
		return apitypes.SkillMachineStatus{}, qerr
	}

	var raw, updStr string
	foundStatus := false
	if qerr := rdb.QueryRow(`SELECT status_json, updated_at FROM skill_machine_status WHERE machine_id = ?`, mid).
		Scan(&raw, &updStr); qerr == nil {
		foundStatus = true
	} else if qerr != sql.ErrNoRows {
		return apitypes.SkillMachineStatus{}, qerr
	}

	if !foundMachine {
		return apitypes.SkillMachineStatus{}, skillNotFoundErr("machine %q not found", mid)
	}
	if !foundStatus {
		return apitypes.SkillMachineStatus{
			MachineID:   mid,
			MachineName: firstNonEmptyStrStore(name, mid),
			Platform:    plat,
			Online:      online == 1,
			SyncState:   apitypes.SkillSyncStatePending,
			Clients:     []apitypes.SkillClientStatus{},
			Conflicts:   []apitypes.SkillConflict{},
		}, nil
	}
	var st apitypes.SkillMachineStatus
	if err := json.Unmarshal([]byte(raw), &st); err != nil {
		return apitypes.SkillMachineStatus{}, err
	}
	st = cloneSkillMachineStatus(st)
	st.MachineID = mid
	if st.UpdatedAt.IsZero() {
		st.UpdatedAt, _ = parseSQLiteTime(updStr)
	}
	if foundMachine {
		st.MachineName = firstNonEmptyStrStore(name, st.MachineName, mid)
		st.Platform = firstNonEmptyStrStore(plat, st.Platform)
		st.Online = online == 1
	} else {
		st.MachineName = firstNonEmptyStrStore(st.MachineName, mid)
	}
	return st, nil
}

// ListReferencedSkillBundleSHAs 返回所有技能记录当前引用的 bundle_sha256 集合，供孤儿归档垃圾回收使用。
func (s *SQLiteStore) ListReferencedSkillBundleSHAs() (map[string]struct{}, error) {
	rows, err := s.rdb().Query(`SELECT DISTINCT bundle_sha256 FROM skill_records WHERE bundle_sha256 != ''`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[string]struct{})
	for rows.Next() {
		var sha string
		if err := rows.Scan(&sha); err != nil {
			return nil, err
		}
		sha = strings.ToLower(strings.TrimSpace(sha))
		if sha != "" {
			out[sha] = struct{}{}
		}
	}
	return out, rows.Err()
}
