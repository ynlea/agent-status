package mcpclients

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	// MaxSnapshotsPerTarget 每个目标配置文件最多保留的滚动快照数量。
	MaxSnapshotsPerTarget = 10
	// SnapshotPreviewMaxBytes 快照与当前文件文本预览的最大读取字节数（512 KiB）。
	SnapshotPreviewMaxBytes = 512 * 1024
)

var (
	// ErrSnapshotNotFound 表示找不到指定的快照记录或备份文件。
	ErrSnapshotNotFound = errors.New("client config snapshot not found")
	// ErrUnsafeBackupPath 表示快照备份路径存在路径穿越或非法前缀。
	ErrUnsafeBackupPath = errors.New("unsafe backup file path")
	// ErrCASConflict 表示文件在操作期间被外部并发修改，CAS 校验未通过。
	ErrCASConflict = errors.New("target config file changed concurrently (CAS conflict)")
)

var snapshotIndexMu sync.Mutex

func snapshotIndexPath(snapshotDir string) string {
	return filepath.Join(snapshotDir, "index.json")
}

// resolveSafeBackupPath 校验备份文件相对路径不发生目录穿越，且真实路径严格位于 snapshotDir 内。
func resolveSafeBackupPath(snapshotDir, relPath string) (string, error) {
	if strings.TrimSpace(snapshotDir) == "" {
		return "", fmt.Errorf("%w: empty snapshot directory", ErrUnsafeBackupPath)
	}
	if strings.TrimSpace(relPath) == "" || strings.ContainsRune(relPath, 0) {
		return "", fmt.Errorf("%w: empty or invalid relative path", ErrUnsafeBackupPath)
	}
	if filepath.IsAbs(relPath) || strings.HasPrefix(relPath, "/") || strings.HasPrefix(relPath, "\\") {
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
	absCand, err := filepath.Abs(candidate)
	if err != nil {
		return "", err
	}

	relCheck, err := filepath.Rel(absRoot, absCand)
	if err != nil || relCheck == "." || relCheck == ".." || strings.HasPrefix(relCheck, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("%w: %q escapes root", ErrUnsafeBackupPath, relPath)
	}

	// 若目录与目标文件均已落盘，再通过 EvalSymlinks 验证未被符号链接逃逸出备份根目录。
	if realRoot, err := filepath.EvalSymlinks(absRoot); err == nil {
		if realCand, err := filepath.EvalSymlinks(absCand); err == nil {
			realRel, err := filepath.Rel(realRoot, realCand)
			if err != nil || realRel == "." || realRel == ".." || strings.HasPrefix(realRel, ".."+string(filepath.Separator)) {
				return "", fmt.Errorf("%w: symlink %q escapes snapshot root", ErrUnsafeBackupPath, relPath)
			}
		}
	}
	return absCand, nil
}

func loadSnapshotIndexLocked(snapshotDir string) ([]apitypes.MCPClientSnapshot, error) {
	idxPath := snapshotIndexPath(snapshotDir)
	data, exists, err := ReadBoundedFile(idxPath)
	if err != nil {
		return nil, err
	}
	if !exists || len(bytes.TrimSpace(data)) == 0 {
		return nil, nil
	}
	var items []apitypes.MCPClientSnapshot
	if err := json.Unmarshal(data, &items); err != nil {
		return nil, fmt.Errorf("corrupted snapshot index %q: %w", idxPath, err)
	}
	return items, nil
}

func saveSnapshotIndexLocked(snapshotDir string, items []apitypes.MCPClientSnapshot) error {
	if items == nil {
		items = []apitypes.MCPClientSnapshot{}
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

// recordOrReuseSnapshot 记录目标配置快照；若同目标已存在内容一致（或同为新建文件）的快照则直接复用，并按每目标最多 10 份滚动淘汰。
func recordOrReuseSnapshot(
	env Env,
	snapshotDir string,
	clientID string,
	targetPath string,
	existingBytes []byte,
	existedBefore bool,
	serverKey string,
	archivedUpstreams []string,
	kind string,
) (apitypes.MCPClientSnapshot, bool, error) {
	if strings.TrimSpace(snapshotDir) == "" {
		return apitypes.MCPClientSnapshot{}, false, fmt.Errorf("snapshot directory is required")
	}
	nenv := env.normalized()
	canonClient, ok := ResolvePresetClientID(clientID)
	if !ok {
		canonClient = strings.ToLower(strings.TrimSpace(clientID))
	}
	normTarget := normalizeSlashPath(targetPath)
	targetKey := snapshotTargetKey(canonClient, targetPath, nenv.GOOS)

	var hashBefore string
	if existedBefore {
		hashBefore = sha256Hex(existingBytes)
	}

	snapshotIndexMu.Lock()
	defer snapshotIndexMu.Unlock()

	items, err := loadSnapshotIndexLocked(snapshotDir)
	if err != nil {
		return apitypes.MCPClientSnapshot{}, false, err
	}

	// 逆序检索相同目标下内容哈希完全一致的快照进行去重复用，防止反复回滚造成备份膨胀。
	for i := len(items) - 1; i >= 0; i-- {
		s := items[i]
		if snapshotTargetKey(s.Client, s.TargetPath, nenv.GOOS) != targetKey {
			continue
		}
		if !existedBefore {
			if !s.ExistedBefore {
				return s, true, nil
			}
			continue
		}
		if s.ExistedBefore && s.SHA256Before == hashBefore && s.BackupFile != "" {
			if fullPath, err := resolveSafeBackupPath(snapshotDir, s.BackupFile); err == nil && isRegularFileExists(fullPath) {
				return s, true, nil
			}
		}
	}

	now := time.Now().UTC()
	tsStamp := now.Format("20060102T150405.000Z")
	randSuffix := randomHex(4) // 8 位十六进制

	snap := apitypes.MCPClientSnapshot{
		ID:                fmt.Sprintf("%s-%s-%s", canonClient, tsStamp, randSuffix),
		Client:            canonClient,
		TargetPath:        normTarget,
		ExistedBefore:     existedBefore,
		SHA256Before:      hashBefore,
		CreatedAt:         now,
		ArchivedUpstreams: append([]string(nil), archivedUpstreams...),
		ServerKey:         effectiveServerKey(serverKey),
		Kind:              kind,
	}

	if existedBefore {
		relBackup := fmt.Sprintf("%s/%s-%s.bak", canonClient, tsStamp, randSuffix)
		fullBackupPath, err := resolveSafeBackupPath(snapshotDir, relBackup)
		if err != nil {
			return apitypes.MCPClientSnapshot{}, false, err
		}
		if err := AtomicWriteFile(fullBackupPath, existingBytes); err != nil {
			return apitypes.MCPClientSnapshot{}, false, err
		}
		snap.BackupFile = relBackup
	}

	items = append(items, snap)

	// 按同一目标最多保留 10 份快照（按创建时间与序号降序保留最新 10 份）
	var matchingIdx []int
	for i, s := range items {
		if snapshotTargetKey(s.Client, s.TargetPath, nenv.GOOS) == targetKey {
			matchingIdx = append(matchingIdx, i)
		}
	}
	var evictedFiles []string
	if len(matchingIdx) > MaxSnapshotsPerTarget {
		sort.Slice(matchingIdx, func(a, b int) bool {
			ia, ib := matchingIdx[a], matchingIdx[b]
			ta, tb := items[ia].CreatedAt, items[ib].CreatedAt
			if !ta.Equal(tb) {
				return ta.After(tb)
			}
			return ia > ib
		})
		evictSet := make(map[int]bool, len(matchingIdx)-MaxSnapshotsPerTarget)
		for _, idx := range matchingIdx[MaxSnapshotsPerTarget:] {
			evictSet[idx] = true
			if items[idx].BackupFile != "" {
				evictedFiles = append(evictedFiles, items[idx].BackupFile)
			}
		}
		kept := make([]apitypes.MCPClientSnapshot, 0, len(items)-len(evictSet))
		for i, s := range items {
			if !evictSet[i] {
				kept = append(kept, s)
			}
		}
		items = kept
	}

	if err := saveSnapshotIndexLocked(snapshotDir, items); err != nil {
		return apitypes.MCPClientSnapshot{}, false, err
	}

	cleanupUnreferencedBackupFiles(snapshotDir, items, evictedFiles)
	return snap, false, nil
}

func cleanupUnreferencedBackupFiles(snapshotDir string, remaining []apitypes.MCPClientSnapshot, candidates []string) {
	if len(candidates) == 0 {
		return
	}
	refCount := make(map[string]int, len(remaining))
	for _, s := range remaining {
		if s.BackupFile != "" {
			refCount[s.BackupFile]++
		}
	}
	for _, rel := range dedupeTrimStrings(candidates) {
		if refCount[rel] > 0 {
			continue
		}
		if full, err := resolveSafeBackupPath(snapshotDir, rel); err == nil {
			_ = os.Remove(full)
		}
	}
}

// ListSnapshots 列出快照目录中的备份清单（可按客户端 ID 过滤），并实时计算每条快照是否与当前磁盘文件一致。
func ListSnapshots(env Env, snapshotDir, clientID string) ([]apitypes.MCPClientSnapshot, error) {
	nenv := env.normalized()
	var filterClient string
	if strings.TrimSpace(clientID) != "" {
		if canon, ok := ResolvePresetClientID(clientID); ok {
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

	out := make([]apitypes.MCPClientSnapshot, 0, len(items))
	for _, s := range items {
		if filterClient != "" && s.Client != filterClient {
			continue
		}
		s.MatchesCurrent = computeSnapshotMatchesCurrent(nenv, s)
		out = append(out, s)
	}

	sort.SliceStable(out, func(i, j int) bool {
		return out[i].CreatedAt.After(out[j].CreatedAt)
	})
	return out, nil
}

// GetSnapshotContent 读取指定快照与当前目标文件的对比内容（受 512 KiB 限制，默认脱敏密钥）。
func GetSnapshotContent(env Env, snapshotDir, snapshotID string, includeSecrets bool) (apitypes.MCPClientSnapshotContent, error) {
	nenv := env.normalized()
	snap, err := findSnapshotByID(snapshotDir, snapshotID)
	if err != nil {
		return apitypes.MCPClientSnapshotContent{}, err
	}
	snap.MatchesCurrent = computeSnapshotMatchesCurrent(nenv, snap)

	spec, resolvedTarget, err := ResolveWhitelistedPath(snap.Client, snap.TargetPath, nenv)
	if err != nil {
		return apitypes.MCPClientSnapshotContent{}, err
	}

	var (
		snapText  string
		snapBytes int
		snapTrunc bool
		snapBin   bool
	)
	if snap.ExistedBefore && snap.BackupFile != "" {
		backupPath, err := resolveSafeBackupPath(snapshotDir, snap.BackupFile)
		if err != nil {
			return apitypes.MCPClientSnapshotContent{}, err
		}
		snapText, snapBytes, snapTrunc, snapBin, err = readPreviewText(backupPath, SnapshotPreviewMaxBytes)
		if err != nil {
			if os.IsNotExist(err) {
				return apitypes.MCPClientSnapshotContent{}, fmt.Errorf("%w: backup file missing for %s", ErrSnapshotNotFound, snap.ID)
			}
			return apitypes.MCPClientSnapshotContent{}, err
		}
	}

	var (
		curText     string
		curBytes    int
		curTrunc    bool
		curBin      bool
		curRawBytes []byte
		curExists   bool
	)
	if isRegularFileExists(resolvedTarget) {
		curExists = true
		var readErr error
		curText, curBytes, curTrunc, curBin, readErr = readPreviewText(resolvedTarget, SnapshotPreviewMaxBytes)
		if readErr != nil {
			return apitypes.MCPClientSnapshotContent{}, readErr
		}
		if !curBin && !curTrunc {
			curRawBytes, _, _ = ReadBoundedFile(resolvedTarget)
		}
	}

	// 若该快照记录的是新建文件，模拟从当前文件中精准剥离网关条目后的恢复结果。
	var restoredPreview string
	if !snap.ExistedBefore && curExists && !curBin && len(curRawBytes) > 0 {
		if nextBytes, _, emptyDoc, remErr := RemoveGatewayEntry(spec, curRawBytes, snap.ServerKey); remErr == nil {
			if !emptyDoc {
				restoredPreview = string(nextBytes)
			}
		}
	} else if snap.ExistedBefore && !snapBin {
		restoredPreview = snapText
	}

	if !includeSecrets && !snapBin && !curBin {
		snapText = RedactConfigText(snapText)
		curText = RedactConfigText(curText)
		restoredPreview = RedactConfigText(restoredPreview)
	}

	return apitypes.MCPClientSnapshotContent{
		Snapshot:               snap,
		SnapshotContent:        snapText,
		CurrentContent:         curText,
		RestoredPreviewContent: restoredPreview,
		SnapshotBytes:          snapBytes,
		CurrentBytes:           curBytes,
		Truncated:              snapTrunc || curTrunc,
		Binary:                 snapBin || curBin,
	}, nil
}

// DeleteSnapshots 按 ID 批量删除快照记录及其未被引用的备份文件，绝不触碰实际客户端配置文件。
func DeleteSnapshots(snapshotDir string, ids []string) (apitypes.MCPClientDeleteSnapshotsResult, error) {
	idSet := make(map[string]bool, len(ids))
	var firstID string
	for _, id := range ids {
		trimmed := strings.TrimSpace(id)
		if trimmed != "" {
			if firstID == "" {
				firstID = trimmed
			}
			idSet[trimmed] = true
		}
	}
	if len(idSet) == 0 {
		return apitypes.MCPClientDeleteSnapshotsResult{OK: true, DeletedCount: 0}, nil
	}

	snapshotIndexMu.Lock()
	defer snapshotIndexMu.Unlock()

	items, err := loadSnapshotIndexLocked(snapshotDir)
	if err != nil {
		return apitypes.MCPClientDeleteSnapshotsResult{}, err
	}

	kept := make([]apitypes.MCPClientSnapshot, 0, len(items))
	var deletedFiles []string
	deletedCount := 0
	for _, s := range items {
		if idSet[s.ID] {
			deletedCount++
			if s.BackupFile != "" {
				deletedFiles = append(deletedFiles, s.BackupFile)
			}
			continue
		}
		kept = append(kept, s)
	}

	if deletedCount > 0 {
		if err := saveSnapshotIndexLocked(snapshotDir, kept); err != nil {
			return apitypes.MCPClientDeleteSnapshotsResult{}, err
		}
		cleanupUnreferencedBackupFiles(snapshotDir, kept, deletedFiles)
	}

	res := apitypes.MCPClientDeleteSnapshotsResult{
		OK:           true,
		DeletedCount: deletedCount,
	}
	if len(idSet) == 1 {
		res.ID = firstID
	}
	return res, nil
}

// PruneSnapshots 清理指定客户端（或全部客户端）的旧快照，每个目标仅保留最新的 keepLatest 份。
func PruneSnapshots(snapshotDir, clientID string, keepLatest int) (apitypes.MCPClientDeleteSnapshotsResult, error) {
	if keepLatest < 0 {
		keepLatest = 0
	}
	var filterClient string
	if strings.TrimSpace(clientID) != "" {
		if canon, ok := ResolvePresetClientID(clientID); ok {
			filterClient = canon
		} else {
			filterClient = strings.ToLower(strings.TrimSpace(clientID))
		}
	}

	snapshotIndexMu.Lock()
	defer snapshotIndexMu.Unlock()

	items, err := loadSnapshotIndexLocked(snapshotDir)
	if err != nil {
		return apitypes.MCPClientDeleteSnapshotsResult{}, err
	}

	groups := make(map[string][]int)
	for i, s := range items {
		if filterClient != "" && s.Client != filterClient {
			continue
		}
		key := snapshotTargetKey(s.Client, s.TargetPath, runtime.GOOS)
		groups[key] = append(groups[key], i)
	}

	evictSet := make(map[int]bool)
	var deletedFiles []string
	for _, idxs := range groups {
		sort.Slice(idxs, func(a, b int) bool {
			ia, ib := idxs[a], idxs[b]
			ta, tb := items[ia].CreatedAt, items[ib].CreatedAt
			if !ta.Equal(tb) {
				return ta.After(tb)
			}
			return ia > ib
		})
		if len(idxs) > keepLatest {
			for _, idx := range idxs[keepLatest:] {
				evictSet[idx] = true
				if items[idx].BackupFile != "" {
					deletedFiles = append(deletedFiles, items[idx].BackupFile)
				}
			}
		}
	}

	if len(evictSet) == 0 {
		return apitypes.MCPClientDeleteSnapshotsResult{OK: true, DeletedCount: 0}, nil
	}

	kept := make([]apitypes.MCPClientSnapshot, 0, len(items)-len(evictSet))
	for i, s := range items {
		if !evictSet[i] {
			kept = append(kept, s)
		}
	}
	if err := saveSnapshotIndexLocked(snapshotDir, kept); err != nil {
		return apitypes.MCPClientDeleteSnapshotsResult{}, err
	}
	cleanupUnreferencedBackupFiles(snapshotDir, kept, deletedFiles)

	return apitypes.MCPClientDeleteSnapshotsResult{
		OK:           true,
		DeletedCount: len(evictSet),
	}, nil
}

// RestoreSnapshot 按快照 ID 安全回滚客户端配置文件：
// - 回滚前自动创建或复用一条 pre_restore 保护快照；
// - 原先已存在的文件执行精确字节原子恢复；
// - 原先不存在、由我们新建的文件执行精准剥离网关条目（空文档则删除文件，用户后续新增键予以保留）。
func RestoreSnapshot(env Env, snapshotDir, snapshotID string, expectedSHA256 ...string) (apitypes.MCPClientRestoreResult, error) {
	nenv := env.normalized()
	snap, err := findSnapshotByID(snapshotDir, snapshotID)
	if err != nil {
		return apitypes.MCPClientRestoreResult{}, err
	}

	spec, targetPath, err := ResolveWhitelistedPath(snap.Client, snap.TargetPath, nenv)
	if err != nil {
		return apitypes.MCPClientRestoreResult{}, err
	}

	unlock := acquirePathLock(targetPath, nenv.GOOS)
	defer unlock()

	// 可选 CAS 哈希前置守卫
	if len(expectedSHA256) > 0 && strings.TrimSpace(expectedSHA256[0]) != "" {
		curHash, _, err := fileSHA256(targetPath)
		if err != nil {
			return apitypes.MCPClientRestoreResult{}, err
		}
		if !strings.EqualFold(curHash, strings.TrimSpace(expectedSHA256[0])) {
			return apitypes.MCPClientRestoreResult{}, fmt.Errorf("%w: current sha256 %q != expected %q", ErrCASConflict, curHash, expectedSHA256[0])
		}
	}

	// 幂等检查：若磁盘现状已与快照一致，则直接返回不写盘、不重复建快照。
	if computeSnapshotMatchesCurrent(nenv, snap) {
		return apitypes.MCPClientRestoreResult{
			OK:             true,
			RestoredID:     snap.ID,
			Client:         spec.ID,
			TargetPath:     normalizeSlashPath(targetPath),
			AlreadyMatched: true,
			BackupCreated:  false,
		}, nil
	}

	// 预读备份字节，确认备份文件完好后再执行任何磁盘变更。
	var origBytes []byte
	if snap.ExistedBefore {
		if snap.BackupFile == "" {
			return apitypes.MCPClientRestoreResult{}, fmt.Errorf("%w: empty backup file for %s", ErrSnapshotNotFound, snap.ID)
		}
		backupPath, err := resolveSafeBackupPath(snapshotDir, snap.BackupFile)
		if err != nil {
			return apitypes.MCPClientRestoreResult{}, err
		}
		data, exists, err := ReadBoundedFile(backupPath)
		if err != nil {
			return apitypes.MCPClientRestoreResult{}, err
		}
		if !exists {
			return apitypes.MCPClientRestoreResult{}, fmt.Errorf("%w: backup file %q missing", ErrSnapshotNotFound, snap.BackupFile)
		}
		origBytes = data
	}

	// 记录或复用 pre_restore 保护备份
	curBytes, curExists, err := ReadBoundedFile(targetPath)
	if err != nil {
		return apitypes.MCPClientRestoreResult{}, err
	}
	preSnap, reused, err := recordOrReuseSnapshot(
		nenv,
		snapshotDir,
		spec.ID,
		targetPath,
		curBytes,
		curExists,
		snap.ServerKey,
		nil,
		apitypes.MCPSnapshotKindPreRestore,
	)
	if err != nil {
		return apitypes.MCPClientRestoreResult{}, err
	}

	res := apitypes.MCPClientRestoreResult{
		OK:                   true,
		RestoredID:           snap.ID,
		Client:               spec.ID,
		TargetPath:           normalizeSlashPath(targetPath),
		PreRestoreSnapshotID: preSnap.ID,
		ReusedExistingBackup: reused,
		BackupCreated:        !reused,
	}

	if snap.ExistedBefore {
		if err := AtomicWriteFile(targetPath, origBytes); err != nil {
			return apitypes.MCPClientRestoreResult{}, err
		}
		res.RemovedFile = false
		return res, nil
	}

	// 新建文件回滚：3 次 CAS 循环精准移除网关条目，文档清空时删除该文件。
	removedFile, err := removeGatewayFromCreatedFileCAS(spec, targetPath, snap.ServerKey)
	if err != nil {
		return apitypes.MCPClientRestoreResult{}, err
	}
	res.RemovedFile = removedFile
	return res, nil
}

func removeGatewayFromCreatedFileCAS(spec ClientSpec, targetPath, serverKey string) (bool, error) {
	for attempt := 0; attempt < MaxApplyCASAttempts; attempt++ {
		curBytes, exists, err := ReadBoundedFile(targetPath)
		if err != nil {
			return false, err
		}
		if !exists {
			return false, nil
		}
		expectedHash := sha256Hex(curBytes)

		nextBytes, changed, emptyDoc, err := RemoveGatewayEntry(spec, curBytes, serverKey)
		if err != nil {
			return false, err
		}
		if !changed {
			return false, nil
		}

		// CAS 校验：确认写/删前文件未被外部篡改
		latestHash, latestExists, err := fileSHA256(targetPath)
		if err != nil {
			return false, err
		}
		if !latestExists {
			return false, nil
		}
		if latestHash != expectedHash {
			continue
		}

		if emptyDoc {
			resolved, err := resolveAtomicWriteTarget(targetPath)
			if err != nil {
				return false, err
			}
			if err := os.Remove(resolved); err != nil && !os.IsNotExist(err) {
				return false, err
			}
			return true, nil
		}

		if err := AtomicWriteFile(targetPath, nextBytes); err != nil {
			return false, err
		}
		return false, nil
	}
	return false, ErrCASConflict
}

func findSnapshotByID(snapshotDir, snapshotID string) (apitypes.MCPClientSnapshot, error) {
	id := strings.TrimSpace(snapshotID)
	if id == "" {
		return apitypes.MCPClientSnapshot{}, fmt.Errorf("%w: empty id", ErrSnapshotNotFound)
	}
	snapshotIndexMu.Lock()
	items, err := loadSnapshotIndexLocked(snapshotDir)
	snapshotIndexMu.Unlock()
	if err != nil {
		return apitypes.MCPClientSnapshot{}, err
	}
	for _, s := range items {
		if s.ID == id {
			return s, nil
		}
	}
	return apitypes.MCPClientSnapshot{}, fmt.Errorf("%w: %s", ErrSnapshotNotFound, id)
}

func computeSnapshotMatchesCurrent(env Env, snap apitypes.MCPClientSnapshot) bool {
	spec, targetPath, err := ResolveWhitelistedPath(snap.Client, snap.TargetPath, env)
	if err != nil {
		return false
	}
	curBytes, exists, err := ReadBoundedFile(targetPath)
	if err != nil {
		return false
	}
	if snap.ExistedBefore {
		if !exists {
			return false
		}
		return sha256Hex(curBytes) == snap.SHA256Before
	}
	if !exists {
		return true
	}
	_, changed, _, err := RemoveGatewayEntry(spec, curBytes, snap.ServerKey)
	return err == nil && !changed
}

// readPreviewText 以受限字节数读取文本预览并检测二进制内容（含 NUL 字节或截断对齐后仍非法 UTF-8）。
func readPreviewText(p string, maxBytes int) (text string, totalBytes int, truncated bool, binary bool, err error) {
	f, err := os.Open(p)
	if err != nil {
		return "", 0, false, false, err
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil {
		return "", 0, false, false, err
	}
	totalBytes = int(st.Size())

	buf, err := io.ReadAll(io.LimitReader(f, int64(maxBytes+1)))
	if err != nil {
		return "", totalBytes, false, false, err
	}
	if len(buf) > maxBytes {
		truncated = true
		buf = buf[:maxBytes]
	}

	if bytes.IndexByte(buf, 0) >= 0 {
		return "", totalBytes, truncated, true, nil
	}

	// 若在多字节 UTF-8 字符中间截断，最多回退 3 个尾字节寻找合法 UTF-8 边界。
	if truncated {
		for trim := 0; trim <= 3 && len(buf) > 0; trim++ {
			if utf8.Valid(buf) {
				break
			}
			buf = buf[:len(buf)-1]
		}
	}
	if !utf8.Valid(buf) {
		return "", totalBytes, truncated, true, nil
	}
	return string(buf), totalBytes, truncated, false, nil
}
