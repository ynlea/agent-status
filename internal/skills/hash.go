package skills

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

var (
	// ErrSymlinkEscape 表示目录树中存在指向根目录外部或损坏的符号链接。
	ErrSymlinkEscape = errors.New("symlink escapes skill root directory")
)

// TreeHashResult 保存技能目录树的确定性哈希与轻量文件清单。
type TreeHashResult struct {
	TreeSHA256 string                    `json:"tree_sha256"`
	FileCount  int                       `json:"file_count"`
	TotalBytes int64                     `json:"total_bytes"`
	Files      []apitypes.SkillFileEntry `json:"files"`
}

// ShouldExcludeEntryName 判断单个文件或目录名是否应从技能哈希、归档与审计中排除。
func ShouldExcludeEntryName(name string) bool {
	switch name {
	case ".git", "__pycache__", ".DS_Store", apitypes.SkillTrackedManifestFilename:
		return true
	default:
		return false
	}
}

// ShouldExcludeRelPath 判断以正斜杠分隔的相对路径中是否包含应排除的目录或文件段。
func ShouldExcludeRelPath(relSlash string) bool {
	cleaned := strings.Trim(path.Clean("/"+strings.ReplaceAll(relSlash, "\\", "/")), "/")
	if cleaned == "" || cleaned == "." {
		return false
	}
	for _, seg := range strings.Split(cleaned, "/") {
		if ShouldExcludeEntryName(seg) {
			return true
		}
	}
	return false
}

// IsBinaryContent 判断字节切片是否为二进制内容（含 NUL 字节或非合法 UTF-8 均视为二进制）。
func IsBinaryContent(data []byte) bool {
	if len(data) == 0 {
		return false
	}
	if bytes.IndexByte(data, 0) >= 0 {
		return true
	}
	return !utf8.Valid(data)
}

// NormalizeTextCRLF 将文本字节中的 Windows CRLF 统一规范为 LF，保证跨平台哈希一致。
func NormalizeTextCRLF(data []byte) []byte {
	if bytes.Index(data, []byte("\r\n")) < 0 {
		return data
	}
	return bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n"))
}

// NormalizeFileContentForHash 对文本文件规范化 CRLF，对二进制文件保持原始字节不变。
func NormalizeFileContentForHash(data []byte) (normalized []byte, isBinary bool) {
	if IsBinaryContent(data) {
		return data, true
	}
	return NormalizeTextCRLF(data), false
}

// HashDir 计算技能目录树的确定性 SHA-256：
// 1. 排除 .git、__pycache__、.DS_Store、.agent-status-skill.json；
// 2. 文本文件统一将 CRLF 规范为 LF，二进制文件保留原字节；
// 3. 按 UTF-8 相对路径（正斜杠）字典序排序；
// 4. 拒绝任何逃逸出根目录的符号链接。
func HashDir(rootDir string) (*TreeHashResult, error) {
	absRoot, err := filepath.Abs(rootDir)
	if err != nil {
		return nil, fmt.Errorf("resolve skill dir %q: %w", rootDir, err)
	}
	realRoot, err := filepath.EvalSymlinks(absRoot)
	if err != nil {
		return nil, fmt.Errorf("eval symlinks for %q: %w", rootDir, err)
	}
	st, err := os.Stat(realRoot)
	if err != nil {
		return nil, err
	}
	if !st.IsDir() {
		return nil, fmt.Errorf("skill path %q is not a directory", rootDir)
	}

	type collectedFile struct {
		entry    apitypes.SkillFileEntry
		normSize int64
	}
	var collected []collectedFile
	visitedDirs := map[string]bool{realRoot: true}

	var walk func(curDir, relPrefix string) error
	walk = func(curDir, relPrefix string) error {
		entries, err := os.ReadDir(curDir)
		if err != nil {
			return err
		}
		for _, ent := range entries {
			name := ent.Name()
			if ShouldExcludeEntryName(name) {
				continue
			}
			fullPath := filepath.Join(curDir, name)
			relSlash := name
			if relPrefix != "" {
				relSlash = relPrefix + "/" + name
			}

			linfo, err := os.Lstat(fullPath)
			if err != nil {
				return err
			}

			targetPath := fullPath
			targetInfo := linfo
			// 检查符号链接或 Windows 联接（fs.ModeIrregular），防止逃逸出根目录或死循环。
			if linfo.Mode()&os.ModeSymlink != 0 || linfo.Mode()&fs.ModeIrregular != 0 {
				resolved, err := filepath.EvalSymlinks(fullPath)
				if err != nil {
					return fmt.Errorf("%w: %s (%v)", ErrSymlinkEscape, relSlash, err)
				}
				if !isPathWithinRoot(realRoot, resolved) {
					return fmt.Errorf("%w: %s -> %s", ErrSymlinkEscape, relSlash, resolved)
				}
				rinfo, err := os.Stat(resolved)
				if err != nil {
					return fmt.Errorf("%w: %s (%v)", ErrSymlinkEscape, relSlash, err)
				}
				targetPath = resolved
				targetInfo = rinfo
			}

			if targetInfo.IsDir() {
				canonDir, err := filepath.EvalSymlinks(targetPath)
				if err != nil {
					return err
				}
				if visitedDirs[canonDir] {
					continue
				}
				visitedDirs[canonDir] = true
				if err := walk(targetPath, relSlash); err != nil {
					return err
				}
				continue
			}

			if !targetInfo.Mode().IsRegular() {
				continue
			}

			raw, err := os.ReadFile(targetPath)
			if err != nil {
				return fmt.Errorf("read %s: %w", relSlash, err)
			}
			norm, isBin := NormalizeFileContentForHash(raw)
			sum := sha256.Sum256(norm)
			hexSum := hex.EncodeToString(sum[:])

			isExec := targetInfo.Mode().Perm()&0111 != 0
			modeStr := "0644"
			if isExec {
				modeStr = "0755"
			}

			collected = append(collected, collectedFile{
				entry: apitypes.SkillFileEntry{
					Path:         relSlash,
					Size:         int64(len(norm)),
					SHA256:       hexSum,
					Mode:         modeStr,
					IsExecutable: isExec,
					IsBinary:     isBin,
				},
				normSize: int64(len(norm)),
			})
		}
		return nil
	}

	if err := walk(realRoot, ""); err != nil {
		return nil, err
	}

	// 按 UTF-8 相对路径严格字典序排序，确保跨操作系统完全一致。
	sort.Slice(collected, func(i, j int) bool {
		return collected[i].entry.Path < collected[j].entry.Path
	})

	treeHasher := sha256.New()
	files := make([]apitypes.SkillFileEntry, 0, len(collected))
	var totalBytes int64
	for _, cf := range collected {
		fmt.Fprintf(treeHasher, "F %s %d %s\n", cf.entry.Path, cf.normSize, cf.entry.SHA256)
		files = append(files, cf.entry)
		totalBytes += cf.normSize
	}

	return &TreeHashResult{
		TreeSHA256: hex.EncodeToString(treeHasher.Sum(nil)),
		FileCount:  len(files),
		TotalBytes: totalBytes,
		Files:      files,
	}, nil
}

// HashFiles 对内存中的相对路径文件映射计算与 HashDir 完全等价的确定性树哈希。
func HashFiles(files map[string][]byte) (string, error) {
	keys := make([]string, 0, len(files))
	cleaned := make(map[string][]byte, len(files))
	for rawPath, data := range files {
		rel, err := sanitizeArchiveRelPath(rawPath)
		if err != nil {
			return "", err
		}
		if ShouldExcludeRelPath(rel) {
			continue
		}
		if _, dup := cleaned[rel]; !dup {
			keys = append(keys, rel)
		}
		cleaned[rel] = data
	}
	sort.Strings(keys)

	treeHasher := sha256.New()
	for _, rel := range keys {
		norm, _ := NormalizeFileContentForHash(cleaned[rel])
		sum := sha256.Sum256(norm)
		fmt.Fprintf(treeHasher, "F %s %d %x\n", rel, len(norm), sum)
	}
	return hex.EncodeToString(treeHasher.Sum(nil)), nil
}

// isPathWithinRoot 检查 candidate 是否严格位于 root 内部（含 root 本身）。
func isPathWithinRoot(root, candidate string) bool {
	rel, err := filepath.Rel(root, candidate)
	if err != nil {
		return false
	}
	if rel == "." {
		return true
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return false
	}
	return true
}

// sanitizeArchiveRelPath 校验并规范化归档/树内的相对路径，严格阻断绝对路径、驱动器盘符、NUL 与 `..` 穿越。
func sanitizeArchiveRelPath(raw string) (string, error) {
	if raw == "" {
		return "", fmt.Errorf("%w: empty path", ErrPathTraversal)
	}
	if strings.ContainsRune(raw, 0) {
		return "", fmt.Errorf("%w: NUL byte in path %q", ErrPathTraversal, raw)
	}
	if strings.HasPrefix(raw, "/") || strings.HasPrefix(raw, "\\") {
		return "", fmt.Errorf("%w: absolute or UNC path %q", ErrPathTraversal, raw)
	}
	// 拦截 Windows 盘符前缀（如 C:\... 或 C:foo）
	if len(raw) >= 2 && ((raw[0] >= 'a' && raw[0] <= 'z') || (raw[0] >= 'A' && raw[0] <= 'Z')) && raw[1] == ':' {
		return "", fmt.Errorf("%w: drive prefix in path %q", ErrPathTraversal, raw)
	}

	normalized := strings.ReplaceAll(raw, "\\", "/")
	parts := strings.Split(normalized, "/")
	cleanParts := make([]string, 0, len(parts))
	for _, seg := range parts {
		if seg == "" || seg == "." {
			continue
		}
		if seg == ".." {
			return "", fmt.Errorf("%w: parent traversal in path %q", ErrPathTraversal, raw)
		}
		// 同样拦截任何段内嵌入 Windows 驱动器前缀（如 foo/C:/bar）
		if len(seg) >= 2 && ((seg[0] >= 'a' && seg[0] <= 'z') || (seg[0] >= 'A' && seg[0] <= 'Z')) && seg[1] == ':' {
			return "", fmt.Errorf("%w: drive prefix segment in path %q", ErrPathTraversal, raw)
		}
		cleanParts = append(cleanParts, seg)
	}
	if len(cleanParts) == 0 {
		return "", fmt.Errorf("%w: empty cleaned path %q", ErrPathTraversal, raw)
	}
	return strings.Join(cleanParts, "/"), nil
}
