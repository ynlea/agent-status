package skillclients

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	// MaxSnapshotsPerHost 每台宿主机在 <skillsDataDir>/snapshots/ 下最多保留的滚动快照数量。
	MaxSnapshotsPerHost = 10
	// SnapshotMaxFiles 单个技能目录快照允许备份/恢复的最大文件数（与归档安全上限保持一致）。
	SnapshotMaxFiles = 500
	// SnapshotMaxTotalBytes 单个技能目录快照允许备份/恢复的最大总字节数（64 MiB）。
	SnapshotMaxTotalBytes int64 = 64 * 1024 * 1024

	SnapshotKindBeforeReplace = "before_replace"
	SnapshotKindBeforeRemove  = "before_remove"
	SnapshotKindPreRestore    = "pre_restore"
	SnapshotKindManual        = "manual"
)

var (
	// ErrSnapshotNotFound 表示找不到指定的快照记录或备份负载目录。
	ErrSnapshotNotFound = errors.New("skill snapshot not found")
	// ErrUnsafeBackupPath 表示快照相对路径存在路径穿越、非法前缀或符号链接逃逸。
	ErrUnsafeBackupPath = errors.New("unsafe snapshot backup path")
	// ErrSnapshotLimitExceeded 表示备份或恢复目录超出文件数或总字节数安全上限。
	ErrSnapshotLimitExceeded = errors.New("snapshot directory exceeds safety limits")
)

// SkillSnapshot 描述一次技能目标目录的滚动备份快照元数据。
type SkillSnapshot struct {
	ID            string    `json:"id"`
	ClientID      string    `json:"client_id"`
	SkillName     string    `json:"skill_name"`
	Scope         Scope     `json:"scope"`
	RootPath      string    `json:"root_path"`
	TargetPath    string    `json:"target_path"`
	BackupRelDir  string    `json:"backup_rel_dir,omitempty"`
	ExistedBefore bool      `json:"existed_before"`
	WasSymlink    bool      `json:"was_symlink,omitempty"`
	SymlinkTarget string    `json:"symlink_target,omitempty"`
	FileCount     int       `json:"file_count"`
	TotalBytes    int64     `json:"total_bytes"`
	TreeSHA256    string    `json:"tree_sha256,omitempty"`
	Reason        string    `json:"reason,omitempty"`
	Kind          string    `json:"kind"`
	CreatedAt     time.Time `json:"created_at"`
}

// SnapshotRequest 指定需要创建目录快照的白名单技能目标与说明。
type SnapshotRequest struct {
	ClientID  string
	RootPath  string           // 可选目标根目录（留空时使用代理主全局目录）
	SkillName string           // 目标技能相对路径（如 my-skill）
	Reason    string           // 可选备注（如 conflict_overwrite）
	Kind      string           // 默认 before_replace
	Projects  []ProjectBinding // 当目标为项目级技能时传入已注册逻辑项目列表
}

// RestoreSnapshotOptions 控制快照回滚行为。
type RestoreSnapshotOptions struct {
	SkipPreRestoreBackup bool             // 默认 false：回滚前自动为当前目标保留 pre_restore 保护快照
	Projects             []ProjectBinding // 当回滚目标为项目级技能时传入已注册逻辑项目（需 WriteEnabled=true）
}

// RestoreSnapshotResult 描述一次快照回滚的执行结果。
type RestoreSnapshotResult struct {
	OK                   bool   `json:"ok"`
	RestoredID           string `json:"restored_id"`
	ClientID             string `json:"client_id"`
	SkillName            string `json:"skill_name"`
	TargetPath           string `json:"target_path"`
	RemovedTarget        bool   `json:"removed_target,omitempty"`
	PreRestoreSnapshotID string `json:"pre_restore_snapshot_id,omitempty"`
}

var snapshotIndexMu sync.Mutex

func snapshotIndexPath(snapshotDir string) string {
	return filepath.Join(snapshotDir, "index.json")
}

// resolveSafeSnapshotPath 校验快照相对路径不包含目录穿越、绝对路径或盘符前缀，
// 且经词法与 EvalSymlinks 解析后严格位于 snapshotDir 内部。
func resolveSafeSnapshotPath(snapshotDir, relPath string) (string, error) {
	if strings.TrimSpace(snapshotDir) == "" {
		return "", fmt.Errorf("%w: empty snapshot directory", ErrUnsafeBackupPath)
	}
	if strings.TrimSpace(relPath) == "" || strings.ContainsRune(relPath, 0) {
		return "", fmt.Errorf("%w: empty or invalid relative path", ErrUnsafeBackupPath)
	}
	if filepath.IsAbs(relPath) || strings.HasPrefix(relPath, "/") || strings.HasPrefix(relPath, `\`) {
		return "", fmt.Errorf("%w: absolute path %q", ErrUnsafeBackupPath, relPath)
	}
	if len(relPath) >= 2 && isASCIIAlpha(relPath[0]) && relPath[1] == ':' {
		return "", fmt.Errorf("%w: drive prefix %q", ErrUnsafeBackupPath, relPath)
	}
	if hasParentTraversal(relPath) {
		return "", fmt.Errorf("%w: parent traversal in %q", ErrUnsafeBackupPath, relPath)
	}

	absRoot, err := filepath.Abs(snapshotDir)
	if err != nil {
		return "", err
	}
	candidate := filepath.Join(absRoot, filepath.FromSlash(relPath))
	validated, err := ValidateContainedPath(absRoot, candidate)
	if err != nil {
		return "", fmt.Errorf("%w: %v", ErrUnsafeBackupPath, err)
	}
	return validated, nil
}

func loadSnapshotIndexLocked(snapshotDir string) ([]SkillSnapshot, error) {
	idxPath := snapshotIndexPath(snapshotDir)
	data, exists, err := ReadBoundedFile(idxPath, DefaultMaxMetaFileBytes)
	if err != nil {
		return nil, err
	}
	if !exists || len(bytes.TrimSpace(data)) == 0 {
		return nil, nil
	}
	var items []SkillSnapshot
	if err := json.Unmarshal(data, &items); err != nil {
		return nil, fmt.Errorf("corrupted skill snapshot index %q: %w", idxPath, err)
	}
	return items, nil
}

func saveSnapshotIndexLocked(snapshotDir string, items []SkillSnapshot) error {
	if items == nil {
		items = []SkillSnapshot{}
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(items); err != nil {
		return err
	}
	return AtomicWriteFile(snapshotIndexPath(snapshotDir), buf.Bytes())
}

// CreateSnapshot 为指定白名单技能目标创建目录快照，并按每宿主机最多 10 份滚动淘汰最旧快照。
func CreateSnapshot(env Env, snapshotDir string, req SnapshotRequest) (SkillSnapshot, error) {
	nenv := env.normalized()
	if strings.TrimSpace(snapshotDir) == "" {
		snapshotDir = CentralSnapshotsDir(DefaultCentralSkillsDir(nenv))
	}
	if strings.TrimSpace(snapshotDir) == "" {
		return SkillSnapshot{}, fmt.Errorf("%w: snapshot directory is required", ErrUnsafeBackupPath)
	}

	targetRoot, targetPath, err := ResolveWhitelistedSkillPath(nenv, req.ClientID, req.RootPath, req.SkillName, false, req.Projects...)
	if err != nil {
		return SkillSnapshot{}, err
	}

	unlock := AcquirePathLock(targetPath, nenv.GOOS)
	defer unlock()

	return createSnapshotUnderPathLock(nenv, snapshotDir, targetRoot, targetPath, req, "")
}

func createSnapshotUnderPathLock(
	nenv Env,
	snapshotDir string,
	targetRoot SkillTargetRoot,
	targetPath string,
	req SnapshotRequest,
	preserveID string,
) (SkillSnapshot, error) {
	if err := os.MkdirAll(snapshotDir, 0o755); err != nil {
		return SkillSnapshot{}, err
	}

	spec, _ := LookupSpec(nenv, targetRoot.ClientID)
	cleanSkillName, err := ValidateSkillRelPath(spec, req.SkillName)
	if err != nil {
		return SkillSnapshot{}, err
	}

	kind := strings.TrimSpace(req.Kind)
	if kind == "" {
		kind = SnapshotKindBeforeReplace
	}

	now := time.Now().UTC()
	tsStamp := now.Format("20060102T150405.000Z")
	randSuffix := randomHex(4)
	snapID := fmt.Sprintf("%s-%s-%s", targetRoot.ClientID, tsStamp, randSuffix)

	snap := SkillSnapshot{
		ID:         snapID,
		ClientID:   targetRoot.ClientID,
		SkillName:  cleanSkillName,
		Scope:      targetRoot.Scope,
		RootPath:   normalizeSlashPath(targetRoot.Path),
		TargetPath: normalizeSlashPath(targetPath),
		Reason:     strings.TrimSpace(req.Reason),
		Kind:       kind,
		CreatedAt:  now,
	}

	lst, lerr := os.Lstat(targetPath)
	switch {
	case lerr != nil && os.IsNotExist(lerr):
		snap.ExistedBefore = false
	case lerr != nil:
		return SkillSnapshot{}, lerr
	default:
		snap.ExistedBefore = true
		isSymlink := lst.Mode()&os.ModeSymlink != 0
		isJunction := !isSymlink && lst.Mode()&fs.ModeIrregular != 0
		if isSymlink {
			lt, rerr := os.Readlink(targetPath)
			if rerr != nil {
				return SkillSnapshot{}, rerr
			}
			snap.WasSymlink = true
			snap.SymlinkTarget = lt
		} else if isJunction {
			if lt, rerr := os.Readlink(targetPath); rerr == nil && lt != "" {
				snap.WasSymlink = true
				snap.SymlinkTarget = lt
			}
		}

		if !snap.WasSymlink {
			st, serr := os.Stat(targetPath)
			if serr != nil {
				return SkillSnapshot{}, serr
			}
			if !st.IsDir() {
				return SkillSnapshot{}, fmt.Errorf("%w: skill target %q is not a directory", ErrInvalidPath, targetPath)
			}
			relBackupDir := snapID
			payloadRel := path.Join(relBackupDir, "payload")
			payloadAbs, perr := resolveSafeSnapshotPath(snapshotDir, payloadRel)
			if perr != nil {
				return SkillSnapshot{}, perr
			}
			fileCount, totalBytes, treeHash, cerr := copyDirBoundedSafe(targetPath, payloadAbs, SnapshotMaxFiles, SnapshotMaxTotalBytes)
			if cerr != nil {
				if backupRootAbs, berr := resolveSafeSnapshotPath(snapshotDir, relBackupDir); berr == nil {
					_ = os.RemoveAll(backupRootAbs)
				}
				return SkillSnapshot{}, cerr
			}
			snap.BackupRelDir = relBackupDir
			snap.FileCount = fileCount
			snap.TotalBytes = totalBytes
			snap.TreeSHA256 = treeHash
		}
	}

	snapshotIndexMu.Lock()
	defer snapshotIndexMu.Unlock()

	items, err := loadSnapshotIndexLocked(snapshotDir)
	if err != nil {
		if snap.BackupRelDir != "" {
			if p, perr := resolveSafeSnapshotPath(snapshotDir, snap.BackupRelDir); perr == nil {
				_ = os.RemoveAll(p)
			}
		}
		return SkillSnapshot{}, err
	}

	items = append(items, snap)
	kept, evictedDirs := applyRollingHostLimit(items, MaxSnapshotsPerHost, preserveID)

	if err := saveSnapshotIndexLocked(snapshotDir, kept); err != nil {
		if snap.BackupRelDir != "" {
			if p, perr := resolveSafeSnapshotPath(snapshotDir, snap.BackupRelDir); perr == nil {
				_ = os.RemoveAll(p)
			}
		}
		return SkillSnapshot{}, err
	}
	cleanupEvictedSnapshotDirs(snapshotDir, kept, evictedDirs)
	return snap, nil
}

// applyRollingHostLimit 按宿主机维度保留最新 limit 份快照（按创建时间与插入顺序倒序），
// 支持指定 preserveIDs 在本次淘汰中免于被误删（例如回滚最旧快照前写入 pre_restore 时保护正在回滚的源快照）。
func applyRollingHostLimit(items []SkillSnapshot, limit int, preserveIDs ...string) (kept []SkillSnapshot, evictedRelDirs []string) {
	if limit < 0 {
		limit = 0
	}
	if len(items) <= limit {
		return items, nil
	}
	preserveSet := make(map[string]bool, len(preserveIDs))
	for _, id := range preserveIDs {
		if trimmed := strings.TrimSpace(id); trimmed != "" {
			preserveSet[trimmed] = true
		}
	}

	idxs := make([]int, len(items))
	for i := range items {
		idxs[i] = i
	}
	sort.Slice(idxs, func(a, b int) bool {
		ia, ib := idxs[a], idxs[b]
		ta, tb := items[ia].CreatedAt, items[ib].CreatedAt
		if !ta.Equal(tb) {
			return ta.After(tb)
		}
		return ia > ib
	})

	keepSet := make(map[int]bool, limit)
	// 先锁定受保护快照，避免回滚最旧快照时在写入 pre_restore 阶段自淘汰。
	for _, idx := range idxs {
		if len(keepSet) >= limit {
			break
		}
		if preserveSet[items[idx].ID] {
			keepSet[idx] = true
		}
	}
	for _, idx := range idxs {
		if len(keepSet) >= limit {
			break
		}
		if !keepSet[idx] {
			keepSet[idx] = true
		}
	}

	kept = make([]SkillSnapshot, 0, len(keepSet))
	for i, s := range items {
		if keepSet[i] {
			kept = append(kept, s)
			continue
		}
		if s.BackupRelDir != "" {
			evictedRelDirs = append(evictedRelDirs, s.BackupRelDir)
		}
	}
	return kept, evictedRelDirs
}

func cleanupEvictedSnapshotDirs(snapshotDir string, remaining []SkillSnapshot, candidates []string) {
	if len(candidates) == 0 {
		return
	}
	inUse := make(map[string]bool, len(remaining))
	for _, s := range remaining {
		if s.BackupRelDir != "" {
			inUse[s.BackupRelDir] = true
		}
	}
	seen := make(map[string]bool, len(candidates))
	for _, rel := range candidates {
		if rel == "" || inUse[rel] || seen[rel] {
			continue
		}
		seen[rel] = true
		if absDir, err := resolveSafeSnapshotPath(snapshotDir, rel); err == nil {
			_ = os.RemoveAll(absDir)
		}
	}
}

// ListSnapshots 列出快照目录中的记录（可按代理 ID 过滤），按创建时间倒序排列。
func ListSnapshots(snapshotDir, clientID string) ([]SkillSnapshot, error) {
	var filterClient string
	if strings.TrimSpace(clientID) != "" {
		if canon, ok := ResolveClientID(clientID); ok {
			filterClient = canon
		} else {
			filterClient = strings.ToLower(strings.TrimSpace(clientID))
		}
	}

	snapshotIndexMu.Lock()
	items, err := loadSnapshotIndexLocked(snapshotDir)
	snapshotIndexMu.Unlock()
	if err != nil {
		return nil, err
	}

	out := make([]SkillSnapshot, 0, len(items))
	for _, s := range items {
		if filterClient != "" && s.ClientID != filterClient {
			continue
		}
		out = append(out, s)
	}
	sort.SliceStable(out, func(i, j int) bool {
		if !out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].CreatedAt.After(out[j].CreatedAt)
		}
		return out[i].ID > out[j].ID
	})
	return out, nil
}

// GetSnapshot 按快照 ID 查询单条快照记录。
func GetSnapshot(snapshotDir, snapshotID string) (SkillSnapshot, error) {
	id := strings.TrimSpace(snapshotID)
	if id == "" {
		return SkillSnapshot{}, fmt.Errorf("%w: empty snapshot id", ErrSnapshotNotFound)
	}
	snapshotIndexMu.Lock()
	items, err := loadSnapshotIndexLocked(snapshotDir)
	snapshotIndexMu.Unlock()
	if err != nil {
		return SkillSnapshot{}, err
	}
	for _, s := range items {
		if s.ID == id {
			return s, nil
		}
	}
	return SkillSnapshot{}, fmt.Errorf("%w: %s", ErrSnapshotNotFound, id)
}

// DeleteSnapshots 按 ID 批量删除快照索引记录并安全清理关联备份目录（绝不触碰实际代理技能目录）。
func DeleteSnapshots(snapshotDir string, ids []string) (int, error) {
	idSet := make(map[string]bool, len(ids))
	for _, id := range ids {
		if trimmed := strings.TrimSpace(id); trimmed != "" {
			idSet[trimmed] = true
		}
	}
	if len(idSet) == 0 {
		return 0, nil
	}

	snapshotIndexMu.Lock()
	defer snapshotIndexMu.Unlock()

	items, err := loadSnapshotIndexLocked(snapshotDir)
	if err != nil {
		return 0, err
	}

	kept := make([]SkillSnapshot, 0, len(items))
	var removedDirs []string
	deleted := 0
	for _, s := range items {
		if idSet[s.ID] {
			deleted++
			if s.BackupRelDir != "" {
				removedDirs = append(removedDirs, s.BackupRelDir)
			}
			continue
		}
		kept = append(kept, s)
	}
	if deleted > 0 {
		if err := saveSnapshotIndexLocked(snapshotDir, kept); err != nil {
			return 0, err
		}
		cleanupEvictedSnapshotDirs(snapshotDir, kept, removedDirs)
	}
	return deleted, nil
}

// PruneSnapshots 按宿主机维度裁剪旧快照，仅保留最新 keepLatest 份。
func PruneSnapshots(snapshotDir string, keepLatest int) (int, error) {
	snapshotIndexMu.Lock()
	defer snapshotIndexMu.Unlock()

	items, err := loadSnapshotIndexLocked(snapshotDir)
	if err != nil {
		return 0, err
	}
	kept, evicted := applyRollingHostLimit(items, keepLatest)
	deleted := len(items) - len(kept)
	if deleted <= 0 {
		return 0, nil
	}
	if err := saveSnapshotIndexLocked(snapshotDir, kept); err != nil {
		return 0, err
	}
	cleanupEvictedSnapshotDirs(snapshotDir, kept, evicted)
	return deleted, nil
}

// RestoreSnapshot 将指定快照安全恢复到原白名单技能路径：
// - 全程执行白名单 + 写入权限校验与 EvalSymlinks 越界检查；
// - 默认在覆盖前自动创建一条 pre_restore 保护快照；
// - 目录恢复采用同父目录临时落盘 + 原子替换，替换失败自动回滚，避免半写入损坏。
func RestoreSnapshot(env Env, snapshotDir, snapshotID string, opts ...RestoreSnapshotOptions) (RestoreSnapshotResult, error) {
	nenv := env.normalized()
	if strings.TrimSpace(snapshotDir) == "" {
		snapshotDir = CentralSnapshotsDir(DefaultCentralSkillsDir(nenv))
	}
	var opt RestoreSnapshotOptions
	if len(opts) > 0 {
		opt = opts[0]
	}

	snap, err := GetSnapshot(snapshotDir, snapshotID)
	if err != nil {
		return RestoreSnapshotResult{}, err
	}

	targetRoot, resolvedTarget, err := ResolveWhitelistedSkillPath(nenv, snap.ClientID, snap.RootPath, snap.SkillName, true, opt.Projects...)
	if err != nil {
		return RestoreSnapshotResult{}, err
	}
	if snap.TargetPath != "" &&
		normalizeComparePath(resolvedTarget, nenv.GOOS) != normalizeComparePath(snap.TargetPath, nenv.GOOS) {
		return RestoreSnapshotResult{}, fmt.Errorf("%w: snapshot target mismatch (%q != %q)", ErrUnsafeBackupPath, snap.TargetPath, resolvedTarget)
	}

	// 提前校验备份负载路径与 EvalSymlinks 包含边界，确保备份完好后再修改目标磁盘。
	var payloadAbs string
	if snap.ExistedBefore && !snap.WasSymlink {
		if strings.TrimSpace(snap.BackupRelDir) == "" {
			return RestoreSnapshotResult{}, fmt.Errorf("%w: missing backup directory for %s", ErrSnapshotNotFound, snap.ID)
		}
		if _, err := resolveSafeSnapshotPath(snapshotDir, snap.BackupRelDir); err != nil {
			return RestoreSnapshotResult{}, err
		}
		payloadRel := path.Join(snap.BackupRelDir, "payload")
		p, err := resolveSafeSnapshotPath(snapshotDir, payloadRel)
		if err != nil {
			return RestoreSnapshotResult{}, err
		}
		st, err := os.Stat(p)
		if err != nil {
			if os.IsNotExist(err) {
				return RestoreSnapshotResult{}, fmt.Errorf("%w: backup payload missing for %s", ErrSnapshotNotFound, snap.ID)
			}
			return RestoreSnapshotResult{}, err
		}
		if !st.IsDir() {
			return RestoreSnapshotResult{}, fmt.Errorf("%w: backup payload is not a directory", ErrUnsafeBackupPath)
		}
		payloadAbs = p
	}

	if snap.ExistedBefore && snap.WasSymlink {
		if strings.TrimSpace(snap.SymlinkTarget) == "" || strings.ContainsRune(snap.SymlinkTarget, 0) {
			return RestoreSnapshotResult{}, fmt.Errorf("%w: invalid symlink target in snapshot %s", ErrUnsafeBackupPath, snap.ID)
		}
	}

	unlock := AcquirePathLock(resolvedTarget, nenv.GOOS)
	defer unlock()

	// 在创建 pre_restore 快照之前先完成临时暂存与负载安全校验：
	// 1. 防止满 10 份滚动上限时写入 pre_restore 提前淘汰当前待回滚的最旧快照；
	// 2. 若备份负载触发越界/超限校验失败，不会污染快照索引，也不会改动目标路径。
	var (
		stagedPath string
		stagedDone bool
	)
	if snap.ExistedBefore {
		parentDir := filepath.Dir(resolvedTarget)
		if err := os.MkdirAll(parentDir, 0o755); err != nil {
			return RestoreSnapshotResult{}, err
		}
		stagedPath = filepath.Join(parentDir, fmt.Sprintf(".%s.restore.%s", filepath.Base(resolvedTarget), randomHex(6)))
		defer func() {
			if !stagedDone && stagedPath != "" {
				_ = removePathEntry(stagedPath)
			}
		}()
		if snap.WasSymlink {
			if err := os.Symlink(snap.SymlinkTarget, stagedPath); err != nil {
				return RestoreSnapshotResult{}, err
			}
		} else {
			if _, _, _, err := copyDirBoundedSafe(payloadAbs, stagedPath, SnapshotMaxFiles, SnapshotMaxTotalBytes); err != nil {
				return RestoreSnapshotResult{}, err
			}
		}
	}

	res := RestoreSnapshotResult{
		OK:         true,
		RestoredID: snap.ID,
		ClientID:   targetRoot.ClientID,
		SkillName:  snap.SkillName,
		TargetPath: normalizeSlashPath(resolvedTarget),
	}

	// 回滚前自动保留 pre_restore 保护快照（直接复用已持有的路径锁，并在淘汰时保护当前 snap.ID）。
	if !opt.SkipPreRestoreBackup {
		preSnap, preErr := createSnapshotUnderPathLock(nenv, snapshotDir, targetRoot, resolvedTarget, SnapshotRequest{
			ClientID:  targetRoot.ClientID,
			RootPath:  targetRoot.Path,
			SkillName: snap.SkillName,
			Reason:    "pre_restore:" + snap.ID,
			Kind:      SnapshotKindPreRestore,
			Projects:  opt.Projects,
		}, snap.ID)
		if preErr != nil {
			return RestoreSnapshotResult{}, preErr
		}
		res.PreRestoreSnapshotID = preSnap.ID
	}

	// 情形 1：快照记录目标原先不存在 -> 删除当前目标目录或链接。
	if !snap.ExistedBefore {
		if err := removePathEntry(resolvedTarget); err != nil {
			return RestoreSnapshotResult{}, err
		}
		res.RemovedTarget = true
		return res, nil
	}

	// 情形 2/3：原子切换已校验暂存的符号链接或真实目录。
	if err := swapPathAtomically(stagedPath, resolvedTarget); err != nil {
		return RestoreSnapshotResult{}, err
	}
	stagedDone = true
	return res, nil
}

func removePathEntry(targetPath string) error {
	lst, err := os.Lstat(targetPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if lst.Mode()&os.ModeSymlink != 0 || lst.Mode()&fs.ModeIrregular != 0 {
		return os.Remove(targetPath)
	}
	return os.RemoveAll(targetPath)
}

// swapPathAtomically 将 stagedPath 替换到 targetPath；若 targetPath 已存在则先移至临时备份名，切换失败自动回退。
func swapPathAtomically(stagedPath, targetPath string) error {
	var oldBackup string
	if _, err := os.Lstat(targetPath); err == nil {
		oldBackup = filepath.Join(filepath.Dir(targetPath), fmt.Sprintf(".%s.prev.%s", filepath.Base(targetPath), randomHex(6)))
		if err := os.Rename(targetPath, oldBackup); err != nil {
			return err
		}
	} else if !os.IsNotExist(err) {
		return err
	}

	if err := os.Rename(stagedPath, targetPath); err != nil {
		if oldBackup != "" {
			_ = os.Rename(oldBackup, targetPath)
		}
		return err
	}
	if oldBackup != "" {
		_ = removePathEntry(oldBackup)
	}
	return nil
}

// copyDirBoundedSafe 安全递归复制技能目录树：
// - 通过 EvalSymlinks 验证所有文件与子目录严格位于 srcRoot 内部，发现越界符号链接即刻阻断（ErrSymlinkEscape）；
// - 强制限制文件总数与总字节数上限；
// - 返回确定性目录树哈希 TreeSHA256。
func copyDirBoundedSafe(srcRoot, dstRoot string, maxFiles int, maxBytes int64) (int, int64, string, error) {
	absSrc, err := filepath.Abs(srcRoot)
	if err != nil {
		return 0, 0, "", err
	}
	realSrc, err := filepath.EvalSymlinks(absSrc)
	if err != nil {
		return 0, 0, "", err
	}
	if err := os.MkdirAll(dstRoot, 0o755); err != nil {
		return 0, 0, "", err
	}

	var (
		fileCount  int
		totalBytes int64
		hashLines  []string
	)

	var walk func(curSrc, curDst, relPrefix string) error
	walk = func(curSrc, curDst, relPrefix string) error {
		entries, err := os.ReadDir(curSrc)
		if err != nil {
			return err
		}
		sort.Slice(entries, func(i, j int) bool {
			return entries[i].Name() < entries[j].Name()
		})

		for _, ent := range entries {
			name := ent.Name()
			if name == "" || name == "." || name == ".." {
				continue
			}
			srcPath := filepath.Join(curSrc, name)
			dstPath := filepath.Join(curDst, name)
			relSlash := name
			if relPrefix != "" {
				relSlash = relPrefix + "/" + name
			}

			lst, err := os.Lstat(srcPath)
			if err != nil {
				return err
			}

			// 符号链接必须经严格边界校验：禁止任何指向 srcRoot 之外的符号链接逃逸。
			if lst.Mode()&os.ModeSymlink != 0 {
				resolved, rerr := resolveSymlinkTarget(srcPath)
				if rerr != nil {
					return rerr
				}
				if err := ensureRelStrictlyInside(realSrc, resolved, relSlash); err != nil {
					return err
				}
				linkTarget, rerr := os.Readlink(srcPath)
				if rerr != nil {
					return rerr
				}
				// 仅保留相对符号链接，若原为指向内部的绝对链接则转换为相对链接以保证跨目录可移植性。
				if filepath.IsAbs(linkTarget) {
					relLink, relErr := filepath.Rel(curSrc, resolved)
					if relErr != nil {
						return relErr
					}
					linkTarget = relLink
				}
				fileCount++
				if fileCount > maxFiles {
					return fmt.Errorf("%w: file count exceeded %d", ErrSnapshotLimitExceeded, maxFiles)
				}
				if err := os.Symlink(linkTarget, dstPath); err != nil {
					return err
				}
				hashLines = append(hashLines, fmt.Sprintf("L\x00%s\x00%s\n", relSlash, filepath.ToSlash(linkTarget)))
				continue
			}

			// 拒绝嵌套 NTFS 联接或特殊设备文件（防止越界或阻塞读取）。
			if lst.Mode()&fs.ModeIrregular != 0 {
				resolved, rerr := filepath.EvalSymlinks(srcPath)
				if rerr != nil {
					return fmt.Errorf("%w: irregular entry %q cannot be verified", ErrSymlinkEscape, relSlash)
				}
				if err := ensureRelStrictlyInside(realSrc, resolved, relSlash); err != nil {
					return err
				}
			}

			if lst.IsDir() {
				// 再次确认真实目录仍严格位于 realSrc 内。
				if realDir, rerr := filepath.EvalSymlinks(srcPath); rerr == nil {
					if err := ensureRelStrictlyInside(realSrc, realDir, relSlash); err != nil {
						return err
					}
				}
				if err := os.MkdirAll(dstPath, 0o755); err != nil {
					return err
				}
				if err := walk(srcPath, dstPath, relSlash); err != nil {
					return err
				}
				continue
			}

			if !lst.Mode().IsRegular() {
				continue
			}

			fileCount++
			if fileCount > maxFiles {
				return fmt.Errorf("%w: file count exceeded %d", ErrSnapshotLimitExceeded, maxFiles)
			}
			if totalBytes+lst.Size() > maxBytes {
				return fmt.Errorf("%w: total size exceeded %d bytes", ErrSnapshotLimitExceeded, maxBytes)
			}

			n, fileHash, err := copySingleRegularFile(srcPath, dstPath, lst.Mode().Perm(), maxBytes-totalBytes)
			if err != nil {
				return err
			}
			totalBytes += n
			hashLines = append(hashLines, fmt.Sprintf("F\x00%s\x00%s\n", relSlash, fileHash))
		}
		return nil
	}

	if err := walk(realSrc, dstRoot, ""); err != nil {
		return 0, 0, "", err
	}

	sort.Strings(hashLines)
	treeHasher := sha256.New()
	for _, line := range hashLines {
		_, _ = treeHasher.Write([]byte(line))
	}
	return fileCount, totalBytes, hex.EncodeToString(treeHasher.Sum(nil)), nil
}

func copySingleRegularFile(srcPath, dstPath string, perm os.FileMode, remainingBudget int64) (int64, string, error) {
	in, err := os.Open(srcPath)
	if err != nil {
		return 0, "", err
	}
	defer in.Close()

	mode := perm
	if mode == 0 {
		mode = 0o644
	}
	out, err := os.OpenFile(dstPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, mode)
	if err != nil {
		return 0, "", err
	}
	defer func() {
		if out != nil {
			_ = out.Close()
		}
	}()

	hasher := sha256.New()
	limited := io.LimitReader(in, remainingBudget+1)
	n, err := io.Copy(io.MultiWriter(out, hasher), limited)
	if err != nil {
		return 0, "", err
	}
	if n > remainingBudget {
		return 0, "", fmt.Errorf("%w: file %q exceeded remaining byte budget", ErrSnapshotLimitExceeded, srcPath)
	}
	if runtime.GOOS != "windows" {
		_ = out.Chmod(mode)
	}
	if err := out.Close(); err != nil {
		out = nil
		return 0, "", err
	}
	out = nil
	return n, hex.EncodeToString(hasher.Sum(nil)), nil
}
