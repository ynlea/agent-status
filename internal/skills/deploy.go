package skills

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// 五态目标分类常量（与 apitypes 保持完全一致）。
const (
	TargetStateAbsent             = apitypes.SkillTargetStateAbsent
	TargetStateManagedClean       = apitypes.SkillTargetStateManagedClean
	TargetStateManagedDirty       = apitypes.SkillTargetStateManagedDirty
	TargetStateSharedByOtherAgent = apitypes.SkillTargetStateSharedByOtherAgent
	TargetStateUnmanagedExternal  = apitypes.SkillTargetStateUnmanagedExternal
)

var (
	// ErrInvalidSkillSlug 表示技能目录名不符合安全命名约束。
	ErrInvalidSkillSlug = errors.New("invalid skill slug")
	// ErrConflictBlocked 表示目标路径处于脏改或未托管状态，Fail-Closed 策略拒绝覆盖或删除。
	ErrConflictBlocked = errors.New("target blocked by fail-closed conflict protection")
	// ErrSnapshotRequired 表示执行 snapshot_and_overwrite 前未提供快照回调或快照目录。
	ErrSnapshotRequired = errors.New("snapshot backup is required before overwriting conflicting target")
	// ErrInvalidConflictAction 表示不支持的冲突处置动作。
	ErrInvalidConflictAction = errors.New("invalid conflict resolution action")
)

// TrackedCopyManifest 写入受管副本根目录 `.agent-status-skill.json`，
// 字段与 internal/skillclients.ManagedSkillManifest 完全对齐，用于识别受管副本与检测本地脏改。
type TrackedCopyManifest struct {
	ManagedBy      string    `json:"managed_by"`
	SchemaVersion  int       `json:"schema_version,omitempty"`
	SkillID        string    `json:"skill_id"`
	SkillSlug      string    `json:"skill_slug,omitempty"`
	DeployedSHA256 string    `json:"deployed_sha256"`
	BundleSHA256   string    `json:"bundle_sha256,omitempty"`
	SourceVersion  string    `json:"source_version,omitempty"`
	ClientID       string    `json:"client_id,omitempty"`
	Scope          string    `json:"scope,omitempty"`
	DeployMode     string    `json:"deploy_mode,omitempty"`
	CentralPath    string    `json:"central_path,omitempty"`
	DeployedAt     time.Time `json:"deployed_at,omitempty"`
}

func isManagedByQingya(managedBy string) bool {
	switch strings.ToLower(strings.TrimSpace(managedBy)) {
	case apitypes.SkillManagedByIdentifier, "qingya", "qingya-skills":
		return true
	default:
		return false
	}
}

// ReadTrackedManifest 读取技能目录下的受管副本追踪清单 `.agent-status-skill.json`。
func ReadTrackedManifest(skillDir string) (*TrackedCopyManifest, bool, error) {
	manifestPath := filepath.Join(skillDir, apitypes.SkillTrackedManifestFilename)
	data, err := os.ReadFile(manifestPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, false, nil
		}
		return nil, false, err
	}
	var m TrackedCopyManifest
	if err := json.Unmarshal(data, &m); err != nil {
		return nil, true, fmt.Errorf("corrupted tracked manifest %q: %w", manifestPath, err)
	}
	return &m, true, nil
}

// WriteTrackedManifest 原子写入 `.agent-status-skill.json` 受管副本追踪清单。
func WriteTrackedManifest(skillDir string, m TrackedCopyManifest) error {
	if m.ManagedBy == "" {
		m.ManagedBy = apitypes.SkillManagedByIdentifier
	}
	if strings.TrimSpace(m.SkillID) == "" {
		m.SkillID = m.SkillSlug
	}
	if m.SchemaVersion <= 0 {
		m.SchemaVersion = 1
	}
	if m.DeployMode == "" {
		m.DeployMode = apitypes.SkillDeployModeCopy
	}
	if m.DeployedAt.IsZero() {
		m.DeployedAt = time.Now().UTC()
	}
	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	manifestPath := filepath.Join(skillDir, apitypes.SkillTrackedManifestFilename)
	return atomicWriteBytes(manifestPath, data, 0o644)
}

// VerifyTrackedCopy 校验受管副本目录是否由轻芽托管且内容哈希与部署清单完全一致（未发生本地脏改）。
func VerifyTrackedCopy(skillDir string) (manifest *TrackedCopyManifest, currentTreeSHA256 string, clean bool, err error) {
	m, exists, err := ReadTrackedManifest(skillDir)
	if err != nil {
		return nil, "", false, err
	}
	if !exists || m == nil || !isManagedByQingya(m.ManagedBy) {
		return m, "", false, nil
	}
	hashRes, err := HashDir(skillDir)
	if err != nil {
		return m, "", false, err
	}
	isClean := m.DeployedSHA256 != "" && hashRes.TreeSHA256 == m.DeployedSHA256
	return m, hashRes.TreeSHA256, isClean, nil
}

// ---- 共享物理目录引用计数账本（ownership.json） ----

// OwnershipEntry 记录单个物理目标技能目录的托管元信息及引用代理列表。
type OwnershipEntry struct {
	CanonicalKey       string    `json:"canonical_key"`
	TargetPath         string    `json:"target_path"`
	SkillID            string    `json:"skill_id"`
	SkillSlug          string    `json:"skill_slug"`
	DeployMode         string    `json:"deploy_mode"`
	CentralPath        string    `json:"central_path,omitempty"`
	DeployedTreeSHA256 string    `json:"deployed_tree_sha256,omitempty"`
	Refs               []string  `json:"refs"`
	UpdatedAt          time.Time `json:"updated_at"`
}

// OwnershipLedger 维护本机全部受管部署目标的物理路径引用计数，支持多代理共享 `~/.agents/skills/` 仲裁。
type OwnershipLedger struct {
	SchemaVersion int                        `json:"schema_version"`
	Entries       map[string]*OwnershipEntry `json:"entries"`
	UpdatedAt     time.Time                  `json:"updated_at"`
}

// NewOwnershipLedger 创建空的本机托管所有权账本。
func NewOwnershipLedger() *OwnershipLedger {
	return &OwnershipLedger{
		SchemaVersion: 1,
		Entries:       make(map[string]*OwnershipEntry),
		UpdatedAt:     time.Now().UTC(),
	}
}

// LoadOwnershipLedger 从磁盘加载所有权账本；文件不存在时返回空账本。
func LoadOwnershipLedger(path string) (*OwnershipLedger, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return NewOwnershipLedger(), nil
		}
		return nil, err
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return NewOwnershipLedger(), nil
	}
	var ledger OwnershipLedger
	if err := json.Unmarshal(data, &ledger); err != nil {
		return nil, fmt.Errorf("corrupted ownership ledger %q: %w", path, err)
	}
	if ledger.Entries == nil {
		ledger.Entries = make(map[string]*OwnershipEntry)
	}
	if ledger.SchemaVersion <= 0 {
		ledger.SchemaVersion = 1
	}
	return &ledger, nil
}

// SaveOwnershipLedger 原子持久化所有权账本（权限 0600）。
func SaveOwnershipLedger(path string, ledger *OwnershipLedger) error {
	if ledger == nil {
		ledger = NewOwnershipLedger()
	}
	if ledger.Entries == nil {
		ledger.Entries = make(map[string]*OwnershipEntry)
	}
	ledger.UpdatedAt = time.Now().UTC()
	data, err := json.MarshalIndent(ledger, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return atomicWriteBytes(path, data, 0o600)
}

// CanonicalTargetKey 计算 `<parentDir>/<slug>` 的规范物理路径键，确保共享同一真实目录的代理命中同一条引用计数记录。
func CanonicalTargetKey(parentDir, slug string) string {
	absParent, err := filepath.Abs(parentDir)
	if err != nil {
		absParent = filepath.Clean(parentDir)
	}
	resolvedParent := resolveDeepestExistingSymlinks(absParent)
	return filepath.Clean(filepath.Join(resolvedParent, slug))
}

func resolveDeepestExistingSymlinks(absPath string) string {
	cur := filepath.Clean(absPath)
	var suffix []string
	for {
		if realPath, err := filepath.EvalSymlinks(cur); err == nil {
			for i := len(suffix) - 1; i >= 0; i-- {
				realPath = filepath.Join(realPath, suffix[i])
			}
			return filepath.Clean(realPath)
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return filepath.Clean(absPath)
		}
		suffix = append(suffix, filepath.Base(cur))
		cur = parent
	}
}

// AddRef 在账本中为规范物理路径登记代理引用（自动去重并排序）。
func (l *OwnershipLedger) AddRef(canonicalKey string, entry OwnershipEntry, refID string) {
	if l == nil {
		return
	}
	if l.Entries == nil {
		l.Entries = make(map[string]*OwnershipEntry)
	}
	now := time.Now().UTC()
	existing, ok := l.Entries[canonicalKey]
	if !ok || existing == nil {
		cp := entry
		cp.CanonicalKey = canonicalKey
		cp.Refs = nil
		if refID != "" {
			cp.Refs = []string{refID}
		}
		cp.UpdatedAt = now
		l.Entries[canonicalKey] = &cp
		l.UpdatedAt = now
		return
	}
	if entry.TargetPath != "" {
		existing.TargetPath = entry.TargetPath
	}
	if entry.SkillID != "" {
		existing.SkillID = entry.SkillID
	}
	if entry.SkillSlug != "" {
		existing.SkillSlug = entry.SkillSlug
	}
	if entry.DeployMode != "" {
		existing.DeployMode = entry.DeployMode
	}
	if entry.CentralPath != "" {
		existing.CentralPath = entry.CentralPath
	}
	if entry.DeployedTreeSHA256 != "" {
		existing.DeployedTreeSHA256 = entry.DeployedTreeSHA256
	}
	if refID != "" && !containsString(existing.Refs, refID) {
		existing.Refs = append(existing.Refs, refID)
		sort.Strings(existing.Refs)
	}
	existing.UpdatedAt = now
	l.UpdatedAt = now
}

// RemoveRef 扣减某个代理对共享物理路径的引用计数；仅当引用归零时删除账本条目。
func (l *OwnershipLedger) RemoveRef(canonicalKey, refID string) (remaining []string, removedEntry bool) {
	if l == nil || l.Entries == nil {
		return nil, false
	}
	existing, ok := l.Entries[canonicalKey]
	if !ok || existing == nil {
		return nil, false
	}
	next := make([]string, 0, len(existing.Refs))
	for _, r := range existing.Refs {
		if r != refID {
			next = append(next, r)
		}
	}
	if len(next) == 0 {
		delete(l.Entries, canonicalKey)
		l.UpdatedAt = time.Now().UTC()
		return nil, true
	}
	existing.Refs = next
	existing.UpdatedAt = time.Now().UTC()
	l.UpdatedAt = time.Now().UTC()
	return append([]string(nil), next...), false
}

// HasOtherRefs 判断除 excludeRefID 外是否仍有其他代理正在引用同一物理路径。
func (l *OwnershipLedger) HasOtherRefs(canonicalKey, excludeRefID string) bool {
	return len(l.OtherRefs(canonicalKey, excludeRefID)) > 0
}

// OtherRefs 返回除 excludeRefID 外仍引用该物理路径的其他代理标识列表。
func (l *OwnershipLedger) OtherRefs(canonicalKey, excludeRefID string) []string {
	if l == nil || l.Entries == nil {
		return nil
	}
	existing, ok := l.Entries[canonicalKey]
	if !ok || existing == nil {
		return nil
	}
	var others []string
	for _, r := range existing.Refs {
		if r != excludeRefID {
			others = append(others, r)
		}
	}
	return others
}

// RefsFor 返回该物理路径当前的全部活跃引用标识副本。
func (l *OwnershipLedger) RefsFor(canonicalKey string) []string {
	if l == nil || l.Entries == nil {
		return nil
	}
	existing, ok := l.Entries[canonicalKey]
	if !ok || existing == nil {
		return nil
	}
	return append([]string(nil), existing.Refs...)
}

// ActiveRefCount 返回该物理路径当前的活跃引用数。
func (l *OwnershipLedger) ActiveRefCount(canonicalKey string) int {
	return len(l.RefsFor(canonicalKey))
}

// ---- 目标路径检查、merge 投影分发与移除引擎 ----

// TargetInspection 描述对单个代理技能目标路径进行只读探测后的完整状态。
type TargetInspection struct {
	TargetPath         string               `json:"target_path"`
	CanonicalKey       string               `json:"canonical_key"`
	State              string               `json:"state"` // 五态分类
	DeployMode         string               `json:"deploy_mode,omitempty"`
	IsSymlink          bool                 `json:"is_symlink,omitempty"`
	SymlinkTarget      string               `json:"symlink_target,omitempty"`
	CurrentTreeSHA256  string               `json:"current_tree_sha256,omitempty"`
	DeployedTreeSHA256 string               `json:"deployed_tree_sha256,omitempty"`
	Manifest           *TrackedCopyManifest `json:"manifest,omitempty"`
	OtherRefs          []string             `json:"other_refs,omitempty"`
	Reason             string               `json:"reason,omitempty"`
}

// InspectTarget 以 Fail-Closed 原则检查目标技能路径的当前磁盘状态，绝不修改磁盘。
func InspectTarget(targetPath, centralSkillDir string, ledger *OwnershipLedger, refID string) (*TargetInspection, error) {
	parentDir := filepath.Dir(targetPath)
	slug := filepath.Base(targetPath)
	canonKey := CanonicalTargetKey(parentDir, slug)

	insp := &TargetInspection{
		TargetPath:   targetPath,
		CanonicalKey: canonKey,
		OtherRefs:    ledger.OtherRefs(canonKey, refID),
	}

	linfo, err := os.Lstat(targetPath)
	if err != nil {
		if os.IsNotExist(err) {
			insp.State = TargetStateAbsent
			return insp, nil
		}
		return nil, err
	}

	// 1. 符号链接判定
	if linfo.Mode()&os.ModeSymlink != 0 {
		insp.IsSymlink = true
		linkTarget, _ := os.Readlink(targetPath)
		insp.SymlinkTarget = linkTarget

		if symlinkPointsToCentral(targetPath, linkTarget, centralSkillDir, ledger, canonKey) {
			insp.State = TargetStateManagedClean
			insp.DeployMode = apitypes.SkillDeployModeSymlink
			if h, err := HashDir(targetPath); err == nil {
				insp.CurrentTreeSHA256 = h.TreeSHA256
				insp.DeployedTreeSHA256 = h.TreeSHA256
			} else {
				insp.Reason = "managed symlink points to missing central store directory"
			}
			return insp, nil
		}

		insp.State = TargetStateUnmanagedExternal
		insp.DeployMode = "external"
		insp.Reason = fmt.Sprintf("external symlink points to %q outside central store", linkTarget)
		if h, err := HashDir(targetPath); err == nil {
			insp.CurrentTreeSHA256 = h.TreeSHA256
		}
		return insp, nil
	}

	// 2. Windows NTFS 目录联接（fs.ModeIrregular）判定
	if linfo.Mode()&fs.ModeIrregular != 0 {
		if resolved, err := filepath.EvalSymlinks(targetPath); err == nil {
			if sameCanonicalPath(resolved, centralSkillDir) {
				insp.State = TargetStateManagedClean
				insp.DeployMode = apitypes.SkillDeployModeJunction
				if h, err := HashDir(resolved); err == nil {
					insp.CurrentTreeSHA256 = h.TreeSHA256
					insp.DeployedTreeSHA256 = h.TreeSHA256
				}
				return insp, nil
			}
		}
		insp.State = TargetStateUnmanagedExternal
		insp.DeployMode = "external"
		insp.Reason = "external directory junction outside central store"
		return insp, nil
	}

	// 3. 普通目录：通过 `.agent-status-skill.json` 区分受管干净副本、受管脏改副本与未托管外部技能。
	if linfo.IsDir() {
		manifest, exists, mErr := ReadTrackedManifest(targetPath)
		if mErr != nil {
			// 存在受管清单但内容损坏，按保守原则判定为 ManagedDirty 拦截覆盖。
			insp.State = TargetStateManagedDirty
			insp.DeployMode = apitypes.SkillDeployModeCopy
			insp.Reason = mErr.Error()
			if h, err := HashDir(targetPath); err == nil {
				insp.CurrentTreeSHA256 = h.TreeSHA256
			}
			return insp, nil
		}
		if exists && manifest != nil && isManagedByQingya(manifest.ManagedBy) {
			insp.Manifest = manifest
			insp.DeployMode = apitypes.SkillDeployModeCopy
			insp.DeployedTreeSHA256 = manifest.DeployedSHA256
			h, hErr := HashDir(targetPath)
			if hErr != nil {
				insp.State = TargetStateManagedDirty
				insp.Reason = fmt.Sprintf("failed to verify managed copy content: %v", hErr)
				return insp, nil
			}
			insp.CurrentTreeSHA256 = h.TreeSHA256
			if manifest.DeployedSHA256 != "" && h.TreeSHA256 == manifest.DeployedSHA256 &&
				(manifest.SkillSlug == "" || manifest.SkillSlug == slug) {
				insp.State = TargetStateManagedClean
				return insp, nil
			}
			insp.State = TargetStateManagedDirty
			insp.Reason = "local modifications detected in managed skill copy"
			return insp, nil
		}

		// 不含轻芽受管清单的真实目录一律视为 UnmanagedExternal，绝不静默覆盖。
		insp.State = TargetStateUnmanagedExternal
		insp.DeployMode = "external"
		insp.Reason = "unmanaged existing directory without agent-status manifest"
		if h, err := HashDir(targetPath); err == nil {
			insp.CurrentTreeSHA256 = h.TreeSHA256
		}
		return insp, nil
	}

	// 4. 非目录普通文件或其他对象占据目标槽位 -> UnmanagedExternal
	insp.State = TargetStateUnmanagedExternal
	insp.DeployMode = "external"
	insp.Reason = "non-directory entry occupies target skill path"
	return insp, nil
}

// DeployRequest 定义单个技能向单个代理目标目录执行 merge 投影的参数。
type DeployRequest struct {
	SkillID         string
	SkillSlug       string
	ClientID        string
	TargetKey       string
	RefID           string // 引用计数唯一键（如 client_id 或 orca:client:account）
	SkillsParentDir string // 代理技能父目录（始终保持为真实目录，绝不整目录软链）
	CentralSkillDir string // 中央受管库中的技能目录（如 ~/.qingya/skills/store/<slug>）
	DeployMode      string // auto | symlink | copy
	CrossBoundary   bool   // 跨边界目标（如 WSL）强制使用受管副本
	BundleSHA256    string
	SourceVersion   string
	ForceOverwrite  bool // 仅允许在显式快照备份后的冲突覆盖流程中设为 true
}

// DeployPlan 描述 PlanDeploy 生成的只读部署预检计划。
type DeployPlan struct {
	TargetPath        string                  `json:"target_path"`
	CanonicalKey      string                  `json:"canonical_key"`
	Action            string                  `json:"action"` // create | update | noop | conflict
	DesiredDeployMode string                  `json:"desired_deploy_mode"`
	PreviousState     string                  `json:"previous_state"`
	CentralTreeSHA256 string                  `json:"central_tree_sha256"`
	Inspection        *TargetInspection       `json:"inspection"`
	Conflict          *apitypes.SkillConflict `json:"conflict,omitempty"`
	Reason            string                  `json:"reason,omitempty"`
}

// DeployResult 描述 ApplyDeploy 的最终执行结果。
type DeployResult struct {
	TargetPath        string                  `json:"target_path"`
	CanonicalKey      string                  `json:"canonical_key"`
	Action            string                  `json:"action"`
	Applied           bool                    `json:"applied"`
	EffectiveMode     string                  `json:"effective_mode,omitempty"`
	PreviousState     string                  `json:"previous_state"`
	ResultState       string                  `json:"result_state"`
	CentralTreeSHA256 string                  `json:"central_tree_sha256,omitempty"`
	SharedRefCount    int                     `json:"shared_ref_count"`
	Conflict          *apitypes.SkillConflict `json:"conflict,omitempty"`
	Reason            string                  `json:"reason,omitempty"`
}

// PlanDeploy 对单个技能投影执行只读三态对比，遇脏改或未托管目录时返回冲突计划（Fail-Closed）。
func PlanDeploy(req DeployRequest, ledger *OwnershipLedger) (*DeployPlan, error) {
	if !apitypes.ValidSkillSlug(req.SkillSlug) {
		return nil, fmt.Errorf("%w: %q", ErrInvalidSkillSlug, req.SkillSlug)
	}
	if strings.TrimSpace(req.SkillsParentDir) == "" {
		return nil, errors.New("empty skills parent directory")
	}
	if strings.TrimSpace(req.CentralSkillDir) == "" {
		return nil, errors.New("empty central skill directory")
	}

	centralHash, err := HashDir(req.CentralSkillDir)
	if err != nil {
		return nil, fmt.Errorf("hash central skill %q: %w", req.CentralSkillDir, err)
	}

	targetPath := filepath.Join(req.SkillsParentDir, req.SkillSlug)
	refID := effectiveRefID(req.RefID, req.ClientID, req.TargetKey)
	insp, err := InspectTarget(targetPath, req.CentralSkillDir, ledger, refID)
	if err != nil {
		return nil, err
	}

	desiredMode := resolveDesiredDeployMode(req.DeployMode, req.CrossBoundary)
	plan := &DeployPlan{
		TargetPath:        targetPath,
		CanonicalKey:      insp.CanonicalKey,
		DesiredDeployMode: desiredMode,
		PreviousState:     insp.State,
		CentralTreeSHA256: centralHash.TreeSHA256,
		Inspection:        insp,
	}

	switch insp.State {
	case TargetStateAbsent:
		plan.Action = apitypes.SkillApplyActionCreate
		plan.Reason = "target absent, ready to deploy"
	case TargetStateManagedClean:
		modeMatches := (desiredMode == apitypes.SkillDeployModeCopy && insp.DeployMode == apitypes.SkillDeployModeCopy) ||
			(desiredMode != apitypes.SkillDeployModeCopy && (insp.DeployMode == apitypes.SkillDeployModeSymlink || insp.DeployMode == apitypes.SkillDeployModeJunction))
		if modeMatches && insp.CurrentTreeSHA256 == centralHash.TreeSHA256 {
			plan.Action = apitypes.SkillApplyActionNoop
			plan.Reason = "already synced with central skill"
		} else {
			plan.Action = apitypes.SkillApplyActionUpdate
			plan.Reason = "managed target differs in hash or deploy mode, safe to update"
		}
	case TargetStateManagedDirty:
		plan.Action = apitypes.SkillApplyActionConflict
		plan.Reason = insp.Reason
		plan.Conflict = buildSkillConflict(req.SkillID, req.SkillSlug, req.ClientID, req.TargetKey, targetPath,
			apitypes.SkillConflictKindManagedDirty, insp, centralHash.TreeSHA256)
	default:
		plan.Action = apitypes.SkillApplyActionConflict
		plan.Reason = insp.Reason
		plan.Conflict = buildSkillConflict(req.SkillID, req.SkillSlug, req.ClientID, req.TargetKey, targetPath,
			apitypes.SkillConflictKindUnmanagedExternal, insp, centralHash.TreeSHA256)
	}

	return plan, nil
}

// ApplyDeploy 按 merge 单技能投影策略落盘技能到代理目标目录，严守 Fail-Closed 冲突保护与引用计数登记。
func ApplyDeploy(req DeployRequest, ledger *OwnershipLedger) (*DeployResult, error) {
	plan, err := PlanDeploy(req, ledger)
	if err != nil {
		return nil, err
	}
	refID := effectiveRefID(req.RefID, req.ClientID, req.TargetKey)

	if plan.Action == apitypes.SkillApplyActionConflict && !req.ForceOverwrite {
		return &DeployResult{
			TargetPath:        plan.TargetPath,
			CanonicalKey:      plan.CanonicalKey,
			Action:            apitypes.SkillApplyActionConflict,
			Applied:           false,
			PreviousState:     plan.PreviousState,
			ResultState:       plan.PreviousState,
			CentralTreeSHA256: plan.CentralTreeSHA256,
			SharedRefCount:    ledger.ActiveRefCount(plan.CanonicalKey),
			Conflict:          plan.Conflict,
			Reason:            plan.Reason,
		}, nil
	}

	absCentral, err := filepath.Abs(req.CentralSkillDir)
	if err != nil {
		return nil, err
	}
	if realCentral, err := filepath.EvalSymlinks(absCentral); err == nil {
		absCentral = realCentral
	}

	if plan.Action == apitypes.SkillApplyActionNoop {
		ledger.AddRef(plan.CanonicalKey, OwnershipEntry{
			TargetPath:         plan.TargetPath,
			SkillID:            req.SkillID,
			SkillSlug:          req.SkillSlug,
			DeployMode:         plan.Inspection.DeployMode,
			CentralPath:        absCentral,
			DeployedTreeSHA256: plan.CentralTreeSHA256,
		}, refID)
		return &DeployResult{
			TargetPath:        plan.TargetPath,
			CanonicalKey:      plan.CanonicalKey,
			Action:            apitypes.SkillApplyActionNoop,
			Applied:           false,
			EffectiveMode:     plan.Inspection.DeployMode,
			PreviousState:     plan.PreviousState,
			ResultState:       TargetStateManagedClean,
			CentralTreeSHA256: plan.CentralTreeSHA256,
			SharedRefCount:    ledger.ActiveRefCount(plan.CanonicalKey),
			Reason:            plan.Reason,
		}, nil
	}

	// 确保代理的 skills/ 父目录为真实目录，绝不软链整个父目录。
	if err := os.MkdirAll(req.SkillsParentDir, 0o755); err != nil {
		return nil, fmt.Errorf("create skills parent dir %q: %w", req.SkillsParentDir, err)
	}

	effectiveMode := plan.DesiredDeployMode
	if effectiveMode == apitypes.SkillDeployModeSymlink {
		if err := deployAsSymlink(absCentral, plan.TargetPath); err != nil {
			// auto 模式下软链失败（如无特权 Windows）自动优雅降级为受管副本。
			if apitypes.NormalizeSkillDeployMode(req.DeployMode) == apitypes.SkillDeployModeAuto {
				effectiveMode = apitypes.SkillDeployModeCopy
			} else {
				return nil, fmt.Errorf("deploy symlink %q -> %q: %w", plan.TargetPath, absCentral, err)
			}
		}
	}

	if effectiveMode == apitypes.SkillDeployModeCopy {
		manifest := TrackedCopyManifest{
			ManagedBy:      apitypes.SkillManagedByIdentifier,
			SchemaVersion:  1,
			SkillID:        req.SkillID,
			SkillSlug:      req.SkillSlug,
			DeployedSHA256: plan.CentralTreeSHA256,
			BundleSHA256:   req.BundleSHA256,
			SourceVersion:  req.SourceVersion,
			ClientID:       req.ClientID,
			DeployMode:     apitypes.SkillDeployModeCopy,
			CentralPath:    absCentral,
			DeployedAt:     time.Now().UTC(),
		}
		if err := deployAsTrackedCopy(absCentral, plan.TargetPath, manifest); err != nil {
			return nil, fmt.Errorf("deploy managed copy to %q: %w", plan.TargetPath, err)
		}
	}

	// 重新计算规范键（此时父目录已确定存在）并登记引用计数。
	canonKey := CanonicalTargetKey(req.SkillsParentDir, req.SkillSlug)
	ledger.AddRef(canonKey, OwnershipEntry{
		TargetPath:         plan.TargetPath,
		SkillID:            req.SkillID,
		SkillSlug:          req.SkillSlug,
		DeployMode:         effectiveMode,
		CentralPath:        absCentral,
		DeployedTreeSHA256: plan.CentralTreeSHA256,
	}, refID)

	action := plan.Action
	if action == apitypes.SkillApplyActionConflict && req.ForceOverwrite {
		action = apitypes.SkillApplyActionUpdate
	}

	return &DeployResult{
		TargetPath:        plan.TargetPath,
		CanonicalKey:      canonKey,
		Action:            action,
		Applied:           true,
		EffectiveMode:     effectiveMode,
		PreviousState:     plan.PreviousState,
		ResultState:       TargetStateManagedClean,
		CentralTreeSHA256: plan.CentralTreeSHA256,
		SharedRefCount:    ledger.ActiveRefCount(canonKey),
	}, nil
}

// RemoveRequest 定义从某个代理目标目录关闭/移除单个技能的参数。
type RemoveRequest struct {
	SkillID         string
	SkillSlug       string
	ClientID        string
	TargetKey       string
	RefID           string
	SkillsParentDir string
	CentralSkillDir string
	ForceRemove     bool // 仅用于显式备份后强制移除受管脏改目录
}

// RemovePlan 描述 PlanRemove 生成的移除预检计划（含共享目录引用仲裁结果）。
type RemovePlan struct {
	TargetPath    string                  `json:"target_path"`
	CanonicalKey  string                  `json:"canonical_key"`
	Action        string                  `json:"action"` // remove | decrement_ref | noop | conflict
	PreviousState string                  `json:"previous_state"`
	OtherRefs     []string                `json:"other_refs,omitempty"`
	Inspection    *TargetInspection       `json:"inspection,omitempty"`
	Conflict      *apitypes.SkillConflict `json:"conflict,omitempty"`
	Reason        string                  `json:"reason,omitempty"`
}

// RemoveResult 描述 ApplyRemove 的最终移除或引用扣减结果。
type RemoveResult struct {
	TargetPath     string                  `json:"target_path"`
	CanonicalKey   string                  `json:"canonical_key"`
	Action         string                  `json:"action"`
	RemovedFromFS  bool                    `json:"removed_from_fs"`
	PreviousState  string                  `json:"previous_state"`
	ResultState    string                  `json:"result_state"`
	RemainingRefs  []string                `json:"remaining_refs,omitempty"`
	SharedRefCount int                     `json:"shared_ref_count"`
	Conflict       *apitypes.SkillConflict `json:"conflict,omitempty"`
	Reason         string                  `json:"reason,omitempty"`
}

// PlanRemove 在移除技能前执行共享目录引用计数仲裁与 Fail-Closed 保护检查。
func PlanRemove(req RemoveRequest, ledger *OwnershipLedger) (*RemovePlan, error) {
	if !apitypes.ValidSkillSlug(req.SkillSlug) {
		return nil, fmt.Errorf("%w: %q", ErrInvalidSkillSlug, req.SkillSlug)
	}
	targetPath := filepath.Join(req.SkillsParentDir, req.SkillSlug)
	canonKey := CanonicalTargetKey(req.SkillsParentDir, req.SkillSlug)
	refID := effectiveRefID(req.RefID, req.ClientID, req.TargetKey)

	// 共享物理目录仲裁：只要还有其他代理在引用该物理路径，仅扣减引用计数，绝不删磁盘文件！
	if others := ledger.OtherRefs(canonKey, refID); len(others) > 0 {
		return &RemovePlan{
			TargetPath:    targetPath,
			CanonicalKey:  canonKey,
			Action:        apitypes.SkillApplyActionDecrementRef,
			PreviousState: TargetStateSharedByOtherAgent,
			OtherRefs:     others,
			Reason:        fmt.Sprintf("physical directory still referenced by %d other agent(s): %s", len(others), strings.Join(others, ", ")),
		}, nil
	}

	insp, err := InspectTarget(targetPath, req.CentralSkillDir, ledger, refID)
	if err != nil {
		return nil, err
	}

	plan := &RemovePlan{
		TargetPath:    targetPath,
		CanonicalKey:  canonKey,
		PreviousState: insp.State,
		Inspection:    insp,
	}

	switch insp.State {
	case TargetStateAbsent:
		plan.Action = apitypes.SkillApplyActionNoop
		plan.Reason = "target already absent"
	case TargetStateManagedClean:
		plan.Action = apitypes.SkillApplyActionRemove
		plan.Reason = "last reference removed and target is clean, safe to remove"
	case TargetStateManagedDirty:
		plan.Action = apitypes.SkillApplyActionConflict
		plan.Reason = insp.Reason
		plan.Conflict = buildSkillConflict(req.SkillID, req.SkillSlug, req.ClientID, req.TargetKey, targetPath,
			apitypes.SkillConflictKindManagedDirty, insp, "")
	default:
		plan.Action = apitypes.SkillApplyActionConflict
		plan.Reason = insp.Reason
		plan.Conflict = buildSkillConflict(req.SkillID, req.SkillSlug, req.ClientID, req.TargetKey, targetPath,
			apitypes.SkillConflictKindUnmanagedExternal, insp, "")
	}
	return plan, nil
}

// ApplyRemove 执行技能移除：共享目录仍有其他引用时仅扣减引用，否则按 Fail-Closed 原则安全删除受管目标。
func ApplyRemove(req RemoveRequest, ledger *OwnershipLedger) (*RemoveResult, error) {
	plan, err := PlanRemove(req, ledger)
	if err != nil {
		return nil, err
	}
	refID := effectiveRefID(req.RefID, req.ClientID, req.TargetKey)

	switch plan.Action {
	case apitypes.SkillApplyActionDecrementRef:
		remaining, _ := ledger.RemoveRef(plan.CanonicalKey, refID)
		return &RemoveResult{
			TargetPath:     plan.TargetPath,
			CanonicalKey:   plan.CanonicalKey,
			Action:         apitypes.SkillApplyActionDecrementRef,
			RemovedFromFS:  false,
			PreviousState:  TargetStateSharedByOtherAgent,
			ResultState:    TargetStateSharedByOtherAgent,
			RemainingRefs:  remaining,
			SharedRefCount: len(remaining),
			Reason:         plan.Reason,
		}, nil

	case apitypes.SkillApplyActionNoop:
		remaining, _ := ledger.RemoveRef(plan.CanonicalKey, refID)
		return &RemoveResult{
			TargetPath:     plan.TargetPath,
			CanonicalKey:   plan.CanonicalKey,
			Action:         apitypes.SkillApplyActionNoop,
			RemovedFromFS:  false,
			PreviousState:  TargetStateAbsent,
			ResultState:    TargetStateAbsent,
			RemainingRefs:  remaining,
			SharedRefCount: len(remaining),
			Reason:         plan.Reason,
		}, nil

	case apitypes.SkillApplyActionConflict:
		// 未托管外部目录绝不允许通过移除接口误删；仅受管脏改且显式 ForceRemove 才允许删除。
		if !req.ForceRemove || plan.PreviousState == TargetStateUnmanagedExternal {
			return &RemoveResult{
				TargetPath:     plan.TargetPath,
				CanonicalKey:   plan.CanonicalKey,
				Action:         apitypes.SkillApplyActionConflict,
				RemovedFromFS:  false,
				PreviousState:  plan.PreviousState,
				ResultState:    plan.PreviousState,
				SharedRefCount: ledger.ActiveRefCount(plan.CanonicalKey),
				Conflict:       plan.Conflict,
				Reason:         plan.Reason,
			}, nil
		}
	}

	if err := removeTargetEntry(plan.TargetPath); err != nil {
		return nil, fmt.Errorf("remove skill target %q: %w", plan.TargetPath, err)
	}
	remaining, _ := ledger.RemoveRef(plan.CanonicalKey, refID)
	return &RemoveResult{
		TargetPath:     plan.TargetPath,
		CanonicalKey:   plan.CanonicalKey,
		Action:         apitypes.SkillApplyActionRemove,
		RemovedFromFS:  true,
		PreviousState:  plan.PreviousState,
		ResultState:    TargetStateAbsent,
		RemainingRefs:  remaining,
		SharedRefCount: len(remaining),
	}, nil
}

// ---- 三选一冲突解决助手（保留本地 / 回写中心库 / 备份快照后以中心为准覆盖） ----

// ResolveConflictRequest 定义三选一冲突处置的输入参数。
type ResolveConflictRequest struct {
	Action          string // keep_local | adopt_to_hub | snapshot_and_overwrite
	SkillID         string
	SkillSlug       string
	ClientID        string
	TargetKey       string
	RefID           string
	SkillsParentDir string
	CentralSkillDir string
	DeployMode      string
	CrossBoundary   bool
	BundleSHA256    string
	SourceVersion   string
	// SnapshotFunc 在 snapshot_and_overwrite 前创建快照并返回快照 ID（优先调用）。
	SnapshotFunc func(targetPath string) (snapshotID string, err error)
	// SnapshotDir 未传 SnapshotFunc 时的内置快照根目录（自动将原目标完整备份至该目录下）。
	SnapshotDir string
}

// ResolveConflictOutcome 描述冲突处置完成后的状态、快照 ID 或回写中心库的新哈希与审计结论。
type ResolveConflictOutcome struct {
	Action            string                      `json:"action"`
	TargetPath        string                      `json:"target_path"`
	ResultState       string                      `json:"result_state"`
	SnapshotID        string                      `json:"snapshot_id,omitempty"`
	AdoptedTreeSHA256 string                      `json:"adopted_tree_sha256,omitempty"`
	Audit             *apitypes.SkillAuditSummary `json:"audit,omitempty"`
	DeployResult      *DeployResult               `json:"deploy_result,omitempty"`
}

// ResolveConflict 执行三选一冲突处置：
// 1. keep_local：保留本地全部内容，仅解除当前代理的受管登记；
// 2. adopt_to_hub：将本地目录回写同步至中央库并返回新树哈希与安全审计结论，同时将目标状态收敛回 ManagedClean；
// 3. snapshot_and_overwrite：强制先创建完整快照备份，再以中央库版本覆盖目标。
func ResolveConflict(req ResolveConflictRequest, ledger *OwnershipLedger) (*ResolveConflictOutcome, error) {
	if !apitypes.ValidSkillConflictAction(req.Action) {
		return nil, fmt.Errorf("%w: %q", ErrInvalidConflictAction, req.Action)
	}
	if !apitypes.ValidSkillSlug(req.SkillSlug) {
		return nil, fmt.Errorf("%w: %q", ErrInvalidSkillSlug, req.SkillSlug)
	}
	targetPath := filepath.Join(req.SkillsParentDir, req.SkillSlug)
	canonKey := CanonicalTargetKey(req.SkillsParentDir, req.SkillSlug)
	refID := effectiveRefID(req.RefID, req.ClientID, req.TargetKey)

	switch strings.ToLower(strings.TrimSpace(req.Action)) {
	case apitypes.SkillConflictActionKeepLocal:
		// 绝不修改或删除用户本地技能文件，仅解除当前代理引用；若不再受其他代理引用则移除受管标记文件。
		remaining, _ := ledger.RemoveRef(canonKey, refID)
		if len(remaining) == 0 {
			manifestPath := filepath.Join(targetPath, apitypes.SkillTrackedManifestFilename)
			if linfo, err := os.Lstat(targetPath); err == nil && linfo.IsDir() && linfo.Mode()&os.ModeSymlink == 0 {
				_ = os.Remove(manifestPath)
			}
		}
		return &ResolveConflictOutcome{
			Action:      apitypes.SkillConflictActionKeepLocal,
			TargetPath:  targetPath,
			ResultState: TargetStateUnmanagedExternal,
		}, nil

	case apitypes.SkillConflictActionAdoptToHub:
		if strings.TrimSpace(req.CentralSkillDir) == "" {
			return nil, errors.New("central skill dir is required for adopt_to_hub")
		}
		// 1. 校验本地目标哈希与静态安全审计。
		localHash, err := HashDir(targetPath)
		if err != nil {
			return nil, fmt.Errorf("hash local skill %q: %w", targetPath, err)
		}
		auditSummary, err := AuditDir(targetPath)
		if err != nil {
			return nil, fmt.Errorf("audit local skill %q: %w", targetPath, err)
		}

		// 2. 若目标与中央库并非同一物理路径，则原子拷贝本地技能内容覆盖中央库。
		if !sameCanonicalPath(targetPath, req.CentralSkillDir) {
			if err := replaceDirAtomically(targetPath, req.CentralSkillDir, nil); err != nil {
				return nil, fmt.Errorf("adopt local skill into central store %q: %w", req.CentralSkillDir, err)
			}
		}

		absCentral, err := filepath.Abs(req.CentralSkillDir)
		if err != nil {
			absCentral = req.CentralSkillDir
		}
		if realCentral, err := filepath.EvalSymlinks(absCentral); err == nil {
			absCentral = realCentral
		}

		// 3. 确保本地目标收敛回 ManagedClean：
		//    - 若原目标是外部符号链接（未指向中央库）或策略要求受管副本，则重新投影至中央库；
		//    - 若原目标是真实目录，则写入最新 `.agent-status-skill.json` 清单。
		desiredMode := resolveDesiredDeployMode(req.DeployMode, req.CrossBoundary)
		deployMode := apitypes.SkillDeployModeCopy
		if linfo, err := os.Lstat(targetPath); err == nil && linfo.Mode()&os.ModeSymlink != 0 {
			linkTarget, _ := os.Readlink(targetPath)
			alreadyLinkedToCentral := symlinkPointsToCentral(targetPath, linkTarget, absCentral, nil, canonKey)
			if desiredMode == apitypes.SkillDeployModeCopy {
				if err := deployAsTrackedCopy(absCentral, targetPath, TrackedCopyManifest{
					ManagedBy:      apitypes.SkillManagedByIdentifier,
					SchemaVersion:  1,
					SkillID:        req.SkillID,
					SkillSlug:      req.SkillSlug,
					DeployedSHA256: localHash.TreeSHA256,
					SourceVersion:  "local-adopted",
					ClientID:       req.ClientID,
					DeployMode:     apitypes.SkillDeployModeCopy,
					CentralPath:    absCentral,
					DeployedAt:     time.Now().UTC(),
				}); err != nil {
					return nil, fmt.Errorf("convert adopted symlink to managed copy: %w", err)
				}
				deployMode = apitypes.SkillDeployModeCopy
			} else if alreadyLinkedToCentral {
				deployMode = apitypes.SkillDeployModeSymlink
			} else {
				if err := deployAsSymlink(absCentral, targetPath); err != nil {
					if apitypes.NormalizeSkillDeployMode(req.DeployMode) == apitypes.SkillDeployModeAuto {
						if cerr := deployAsTrackedCopy(absCentral, targetPath, TrackedCopyManifest{
							ManagedBy:      apitypes.SkillManagedByIdentifier,
							SchemaVersion:  1,
							SkillID:        req.SkillID,
							SkillSlug:      req.SkillSlug,
							DeployedSHA256: localHash.TreeSHA256,
							SourceVersion:  "local-adopted",
							ClientID:       req.ClientID,
							DeployMode:     apitypes.SkillDeployModeCopy,
							CentralPath:    absCentral,
							DeployedAt:     time.Now().UTC(),
						}); cerr != nil {
							return nil, fmt.Errorf("redeploy adopted target: %w", cerr)
						}
						deployMode = apitypes.SkillDeployModeCopy
					} else {
						return nil, fmt.Errorf("repoint adopted symlink %q -> %q: %w", targetPath, absCentral, err)
					}
				} else {
					deployMode = apitypes.SkillDeployModeSymlink
				}
			}
		} else {
			if err := WriteTrackedManifest(targetPath, TrackedCopyManifest{
				ManagedBy:      apitypes.SkillManagedByIdentifier,
				SchemaVersion:  1,
				SkillID:        req.SkillID,
				SkillSlug:      req.SkillSlug,
				DeployedSHA256: localHash.TreeSHA256,
				SourceVersion:  "local-adopted",
				ClientID:       req.ClientID,
				DeployMode:     apitypes.SkillDeployModeCopy,
				CentralPath:    absCentral,
				DeployedAt:     time.Now().UTC(),
			}); err != nil {
				return nil, fmt.Errorf("update tracked manifest after adopt: %w", err)
			}
		}

		ledger.AddRef(canonKey, OwnershipEntry{
			TargetPath:         targetPath,
			SkillID:            req.SkillID,
			SkillSlug:          req.SkillSlug,
			DeployMode:         deployMode,
			CentralPath:        absCentral,
			DeployedTreeSHA256: localHash.TreeSHA256,
		}, refID)

		return &ResolveConflictOutcome{
			Action:            apitypes.SkillConflictActionAdoptToHub,
			TargetPath:        targetPath,
			ResultState:       TargetStateManagedClean,
			AdoptedTreeSHA256: localHash.TreeSHA256,
			Audit:             auditSummary,
		}, nil

	case apitypes.SkillConflictActionSnapshotAndOverwrite:
		// 强制先备份快照再覆盖，绝不允许无备份覆盖冲突目录。
		var snapshotID string
		if _, statErr := os.Lstat(targetPath); statErr == nil {
			switch {
			case req.SnapshotFunc != nil:
				id, err := req.SnapshotFunc(targetPath)
				if err != nil {
					return nil, fmt.Errorf("create pre-overwrite snapshot: %w", err)
				}
				snapshotID = id
			case strings.TrimSpace(req.SnapshotDir) != "":
				id, err := createFallbackDirSnapshot(targetPath, req.SnapshotDir, req.SkillSlug)
				if err != nil {
					return nil, fmt.Errorf("create fallback snapshot: %w", err)
				}
				snapshotID = id
			default:
				return nil, ErrSnapshotRequired
			}
		}

		depRes, err := ApplyDeploy(DeployRequest{
			SkillID:         req.SkillID,
			SkillSlug:       req.SkillSlug,
			ClientID:        req.ClientID,
			TargetKey:       req.TargetKey,
			RefID:           refID,
			SkillsParentDir: req.SkillsParentDir,
			CentralSkillDir: req.CentralSkillDir,
			DeployMode:      req.DeployMode,
			CrossBoundary:   req.CrossBoundary,
			BundleSHA256:    req.BundleSHA256,
			SourceVersion:   req.SourceVersion,
			ForceOverwrite:  true,
		}, ledger)
		if err != nil {
			return nil, err
		}

		return &ResolveConflictOutcome{
			Action:       apitypes.SkillConflictActionSnapshotAndOverwrite,
			TargetPath:   targetPath,
			ResultState:  depRes.ResultState,
			SnapshotID:   snapshotID,
			DeployResult: depRes,
		}, nil

	default:
		return nil, fmt.Errorf("%w: %q", ErrInvalidConflictAction, req.Action)
	}
}

// ---- 内部落盘与原子替换助手 ----

func resolveDesiredDeployMode(mode string, crossBoundary bool) string {
	if crossBoundary {
		return apitypes.SkillDeployModeCopy
	}
	switch apitypes.NormalizeSkillDeployMode(mode) {
	case apitypes.SkillDeployModeCopy:
		return apitypes.SkillDeployModeCopy
	case apitypes.SkillDeployModeSymlink, apitypes.SkillDeployModeJunction, apitypes.SkillDeployModeAuto:
		return apitypes.SkillDeployModeSymlink
	default:
		return apitypes.SkillDeployModeSymlink
	}
}

func effectiveRefID(refID, clientID, targetKey string) string {
	if s := strings.TrimSpace(refID); s != "" {
		return s
	}
	if strings.TrimSpace(targetKey) != "" {
		return strings.TrimSpace(clientID) + ":" + strings.TrimSpace(targetKey)
	}
	return strings.TrimSpace(clientID)
}

func buildSkillConflict(skillID, slug, clientID, targetKey, targetPath, kind string, insp *TargetInspection, expectedSHA string) *apitypes.SkillConflict {
	return &apitypes.SkillConflict{
		ID:                 fmt.Sprintf("%s:%s:%s", effectiveRefID("", clientID, targetKey), slug, kind),
		SkillID:            skillID,
		SkillSlug:          slug,
		ClientID:           clientID,
		TargetKey:          targetKey,
		TargetPath:         targetPath,
		Kind:               kind,
		State:              insp.State,
		ExpectedTreeSHA256: expectedSHA,
		DeployedTreeSHA256: insp.DeployedTreeSHA256,
		LocalTreeSHA256:    insp.CurrentTreeSHA256,
		Message:            insp.Reason,
		DetectedAt:         time.Now().UTC(),
	}
}

func symlinkPointsToCentral(targetPath, linkTarget, centralSkillDir string, ledger *OwnershipLedger, canonKey string) bool {
	if centralSkillDir != "" {
		if resolved, err := filepath.EvalSymlinks(targetPath); err == nil {
			if sameCanonicalPath(resolved, centralSkillDir) {
				return true
			}
		}
		// 兼容失效悬空软链：比较软链原始指向与期望中央路径。
		absLink := linkTarget
		if !filepath.IsAbs(absLink) {
			absLink = filepath.Join(filepath.Dir(targetPath), linkTarget)
		}
		if sameAbsPath(absLink, centralSkillDir) {
			return true
		}
	}
	if ledger != nil && ledger.Entries != nil {
		if entry, ok := ledger.Entries[canonKey]; ok && entry != nil && entry.CentralPath != "" {
			if resolved, err := filepath.EvalSymlinks(targetPath); err == nil && sameCanonicalPath(resolved, entry.CentralPath) {
				return true
			}
			absLink := linkTarget
			if !filepath.IsAbs(absLink) {
				absLink = filepath.Join(filepath.Dir(targetPath), linkTarget)
			}
			if sameAbsPath(absLink, entry.CentralPath) {
				return true
			}
		}
	}
	return false
}

func sameCanonicalPath(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	ra, errA := filepath.EvalSymlinks(a)
	rb, errB := filepath.EvalSymlinks(b)
	if errA == nil && errB == nil {
		return filepath.Clean(ra) == filepath.Clean(rb)
	}
	return sameAbsPath(a, b)
}

func sameAbsPath(a, b string) bool {
	aa, errA := filepath.Abs(a)
	bb, errB := filepath.Abs(b)
	if errA != nil || errB != nil {
		return filepath.Clean(a) == filepath.Clean(b)
	}
	return filepath.Clean(aa) == filepath.Clean(bb)
}

func deployAsSymlink(absCentral, targetPath string) error {
	// 若目标已存在，先暂存旧目标，创建软链失败时恢复。
	parent := filepath.Dir(targetPath)
	var backupPath string
	if _, err := os.Lstat(targetPath); err == nil {
		backupPath = filepath.Join(parent, ".skill-old-"+randomHex(6))
		if err := os.Rename(targetPath, backupPath); err != nil {
			return err
		}
	}
	if err := os.Symlink(absCentral, targetPath); err != nil {
		if backupPath != "" {
			_ = os.Rename(backupPath, targetPath)
		}
		return err
	}
	if backupPath != "" {
		_ = removeTargetEntry(backupPath)
	}
	return nil
}

func deployAsTrackedCopy(srcDir, targetPath string, manifest TrackedCopyManifest) error {
	return replaceDirAtomically(srcDir, targetPath, &manifest)
}

// replaceDirAtomically 将 srcDir 的受管内容（排除 .git/__pycache__/.DS_Store/.agent-status-skill.json）
// 先复制到同父目录的临时目录，再原子替换 targetPath。
func replaceDirAtomically(srcDir, targetPath string, manifest *TrackedCopyManifest) error {
	parent := filepath.Dir(targetPath)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	stageDir, err := os.MkdirTemp(parent, ".skill-stage-*")
	if err != nil {
		return err
	}
	cleanupStage := true
	defer func() {
		if cleanupStage {
			_ = os.RemoveAll(stageDir)
		}
	}()

	if err := copySkillTree(srcDir, stageDir); err != nil {
		return err
	}
	if manifest != nil {
		if err := WriteTrackedManifest(stageDir, *manifest); err != nil {
			return err
		}
	}

	var backupPath string
	if _, err := os.Lstat(targetPath); err == nil {
		backupPath = filepath.Join(parent, ".skill-old-"+randomHex(6))
		if err := os.Rename(targetPath, backupPath); err != nil {
			return err
		}
	}
	if err := os.Rename(stageDir, targetPath); err != nil {
		if backupPath != "" {
			_ = os.Rename(backupPath, targetPath)
		}
		return err
	}
	cleanupStage = false
	if backupPath != "" {
		_ = removeTargetEntry(backupPath)
	}
	return nil
}

func copySkillTree(srcDir, dstDir string) error {
	absSrc, err := filepath.Abs(srcDir)
	if err != nil {
		return err
	}
	realSrc, err := filepath.EvalSymlinks(absSrc)
	if err != nil {
		return err
	}
	// 按规范真实路径记录已访问目录，彻底阻断内部符号链接环（如 sub/loop -> ..）引发无限递归。
	visitedDirs := map[string]bool{realSrc: true}

	var copyWalk func(curSrc, curDst string) error
	copyWalk = func(curSrc, curDst string) error {
		entries, err := os.ReadDir(curSrc)
		if err != nil {
			return err
		}
		for _, ent := range entries {
			name := ent.Name()
			if ShouldExcludeEntryName(name) {
				continue
			}
			sPath := filepath.Join(curSrc, name)
			dPath := filepath.Join(curDst, name)
			linfo, err := os.Lstat(sPath)
			if err != nil {
				return err
			}
			// 防御性拒绝逃逸出源目录的符号链接。
			if linfo.Mode()&os.ModeSymlink != 0 || linfo.Mode()&fs.ModeIrregular != 0 {
				resolved, err := filepath.EvalSymlinks(sPath)
				if err != nil || !isPathWithinRoot(realSrc, resolved) {
					return fmt.Errorf("%w: %s", ErrSymlinkEscape, name)
				}
				rinfo, err := os.Stat(resolved)
				if err != nil {
					return err
				}
				sPath = resolved
				linfo = rinfo
			}
			if linfo.IsDir() {
				canonDir, err := filepath.EvalSymlinks(sPath)
				if err != nil {
					return err
				}
				if visitedDirs[canonDir] {
					continue
				}
				visitedDirs[canonDir] = true
				if err := os.MkdirAll(dPath, 0o755); err != nil {
					return err
				}
				if err := copyWalk(sPath, dPath); err != nil {
					return err
				}
				continue
			}
			if !linfo.Mode().IsRegular() {
				continue
			}
			data, err := os.ReadFile(sPath)
			if err != nil {
				return err
			}
			mode := safeFileMode(linfo.Mode())
			if err := os.WriteFile(dPath, data, mode); err != nil {
				return err
			}
			_ = os.Chmod(dPath, mode)
		}
		return nil
	}

	return copyWalk(realSrc, dstDir)
}

func removeTargetEntry(targetPath string) error {
	linfo, err := os.Lstat(targetPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if linfo.Mode()&os.ModeSymlink != 0 || !linfo.IsDir() {
		return os.Remove(targetPath)
	}
	return os.RemoveAll(targetPath)
}

func createFallbackDirSnapshot(targetPath, snapshotRootDir, slug string) (string, error) {
	if err := os.MkdirAll(snapshotRootDir, 0o755); err != nil {
		return "", err
	}
	snapID := fmt.Sprintf("snap-%s-%s-%s", slug, time.Now().UTC().Format("20060102T150405Z"), randomHex(4))
	dst := filepath.Join(snapshotRootDir, snapID)
	linfo, err := os.Lstat(targetPath)
	if err != nil {
		return "", err
	}
	if linfo.Mode()&os.ModeSymlink != 0 {
		// 对软链记录指向元数据而非递归删除其源。
		linkTarget, _ := os.Readlink(targetPath)
		meta := map[string]string{
			"snapshot_id":    snapID,
			"target_path":    targetPath,
			"symlink_target": linkTarget,
		}
		raw, _ := json.MarshalIndent(meta, "", "  ")
		if err := os.MkdirAll(dst, 0o755); err != nil {
			return "", err
		}
		if err := os.WriteFile(filepath.Join(dst, "symlink-meta.json"), raw, 0o644); err != nil {
			return "", err
		}
		return snapID, nil
	}
	if !linfo.IsDir() {
		data, err := os.ReadFile(targetPath)
		if err != nil {
			return "", err
		}
		if err := os.MkdirAll(dst, 0o755); err != nil {
			return "", err
		}
		if err := os.WriteFile(filepath.Join(dst, filepath.Base(targetPath)), data, 0o644); err != nil {
			return "", err
		}
		return snapID, nil
	}
	if err := os.MkdirAll(dst, 0o755); err != nil {
		return "", err
	}
	if err := copySkillTree(targetPath, dst); err != nil {
		_ = os.RemoveAll(dst)
		return "", err
	}
	return snapID, nil
}

func containsString(slice []string, target string) bool {
	for _, s := range slice {
		if s == target {
			return true
		}
	}
	return false
}

func randomHex(nBytes int) string {
	b := make([]byte, nBytes)
	if _, err := rand.Read(b); err != nil {
		return fmt.Sprintf("%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(b)
}
