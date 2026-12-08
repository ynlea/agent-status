package mcpclients

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
)

const maxSymlinkHops = 16

var (
	// ErrSymlinkLoop 表示目标路径解析符号链接时检测到循环引用。
	ErrSymlinkLoop = errors.New("symlink cycle detected")
	// ErrSymlinkDepth 表示目标路径的符号链接跳转深度超过安全上限（16 跳）。
	ErrSymlinkDepth = errors.New("symlink depth exceeded limit")
)

type pathLockEntry struct {
	mu   sync.Mutex
	refs int
}

var (
	pathLocksMu sync.Mutex
	pathLocks   = make(map[string]*pathLockEntry)
)

// acquirePathLock 为指定目标配置文件获取进程内按路径维度的互斥锁，避免并发预览/写入/回滚冲突。
func acquirePathLock(targetPath, goos string) func() {
	key := pathLockKey(targetPath, goos)

	pathLocksMu.Lock()
	entry := pathLocks[key]
	if entry == nil {
		entry = &pathLockEntry{}
		pathLocks[key] = entry
	}
	entry.refs++
	pathLocksMu.Unlock()

	entry.mu.Lock()
	return func() {
		entry.mu.Unlock()
		pathLocksMu.Lock()
		entry.refs--
		if entry.refs == 0 {
			delete(pathLocks, key)
		}
		pathLocksMu.Unlock()
	}
}

func pathLockKey(targetPath, goos string) string {
	if resolved, err := resolveAtomicWriteTarget(targetPath); err == nil && resolved != "" {
		if realPath, err := filepath.EvalSymlinks(resolved); err == nil && realPath != "" {
			return normalizeComparePath(realPath, goos)
		}
		dir := filepath.Dir(resolved)
		if realDir, err := filepath.EvalSymlinks(dir); err == nil && realDir != "" {
			return normalizeComparePath(filepath.Join(realDir, filepath.Base(resolved)), goos)
		}
		return normalizeComparePath(resolved, goos)
	}
	return normalizeComparePath(targetPath, goos)
}

// resolveAtomicWriteTarget 最多跟随 16 跳符号链接定位最终目标路径，保护原符号链接不被普通文件覆盖。
func resolveAtomicWriteTarget(targetPath string) (string, error) {
	cur := filepath.Clean(targetPath)
	visited := make(map[string]bool, 4)

	for hop := 0; hop <= maxSymlinkHops; hop++ {
		normCur := normalizeSlashPath(cur)
		if visited[normCur] {
			return "", fmt.Errorf("%w: %s", ErrSymlinkLoop, targetPath)
		}
		visited[normCur] = true

		st, err := os.Lstat(cur)
		if err != nil {
			if os.IsNotExist(err) {
				return cur, nil
			}
			return "", err
		}
		if st.Mode()&os.ModeSymlink == 0 {
			return cur, nil
		}
		if hop == maxSymlinkHops {
			return "", fmt.Errorf("%w: %s", ErrSymlinkDepth, targetPath)
		}
		linkTarget, err := os.Readlink(cur)
		if err != nil {
			return "", err
		}
		if !filepath.IsAbs(linkTarget) {
			linkTarget = filepath.Join(filepath.Dir(cur), linkTarget)
		}
		cur = filepath.Clean(linkTarget)
	}
	return "", fmt.Errorf("%w: %s", ErrSymlinkDepth, targetPath)
}

// AtomicWriteFile 解析符号链接后在目标同目录写入临时文件、fsync 并原子重命名，保留原文件权限。
func AtomicWriteFile(targetPath string, data []byte) error {
	resolved, err := resolveAtomicWriteTarget(targetPath)
	if err != nil {
		return err
	}
	dir := filepath.Dir(resolved)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}

	// 新建文件默认权限 0600，已有文件尽量保留原权限位。
	mode := os.FileMode(0o600)
	if st, err := os.Stat(resolved); err == nil {
		if st.IsDir() {
			return fmt.Errorf("target path %q is a directory", resolved)
		}
		if perm := st.Mode().Perm(); perm != 0 {
			mode = perm
		}
	}

	tmpPath, f, err := createSiblingTempFile(dir, filepath.Base(resolved))
	if err != nil {
		return err
	}
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if runtime.GOOS != "windows" {
		if err := f.Chmod(mode); err != nil {
			_ = f.Close()
			return err
		}
	}
	if err := f.Close(); err != nil {
		return err
	}

	if err := os.Rename(tmpPath, resolved); err != nil {
		return err
	}
	cleanup = false

	// 尽力刷盘目录项以提升断电安全性（Windows 忽略目录 fsync 错误）
	if runtime.GOOS != "windows" {
		if df, err := os.Open(dir); err == nil {
			_ = df.Sync()
			_ = df.Close()
		}
	}
	return nil
}

func createSiblingTempFile(dir, baseName string) (string, *os.File, error) {
	for attempt := 0; attempt < 8; attempt++ {
		suffix := randomHex(8)
		tmpName := fmt.Sprintf(".%s.tmp.%s", baseName, suffix)
		tmpPath := filepath.Join(dir, tmpName)
		f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err == nil {
			return tmpPath, f, nil
		}
		if !os.IsExist(err) {
			return "", nil, err
		}
	}
	return "", nil, fmt.Errorf("failed to allocate unique temp file in %s", dir)
}

func randomHex(numBytes int) string {
	b := make([]byte, numBytes)
	if _, err := rand.Read(b); err != nil {
		return "00000000"
	}
	return hex.EncodeToString(b)
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func fileSHA256(targetPath string) (hash string, existed bool, err error) {
	data, exists, err := ReadBoundedFile(targetPath)
	if err != nil {
		return "", exists, err
	}
	if !exists {
		return "", false, nil
	}
	return sha256Hex(data), true, nil
}
