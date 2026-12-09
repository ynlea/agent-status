package skillclients

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
)

const (
	maxSymlinkHops = 16
	// DefaultMaxMetaFileBytes 限制单次读取索引或清单文件的默认上限（4 MiB）。
	DefaultMaxMetaFileBytes int64 = 4 * 1024 * 1024
)

var (
	// ErrInvalidPath 表示路径格式非法（空路径、非法字符或不符合相对/绝对路径约束）。
	ErrInvalidPath = errors.New("invalid skill path")
	// ErrPathTraversal 表示路径包含空字节或向上级目录穿越（..）。
	ErrPathTraversal = errors.New("path traversal not allowed")
	// ErrPathNotWhitelisted 表示目标路径不在当前代理与已注册项目的允许白名单内。
	ErrPathNotWhitelisted = errors.New("target path is not in skill root allowlist")
	// ErrProjectWriteDisabled 表示该注册项目未显式开启受管技能写入权限。
	ErrProjectWriteDisabled = errors.New("project skill writing is disabled for this project")
	// ErrReservedSkillName 表示技能名命中目标代理内部保留目录（如 synced、.system）。
	ErrReservedSkillName = errors.New("skill name is reserved by target client")
	// ErrSymlinkEscape 表示符号链接目标逃逸出受限根目录。
	ErrSymlinkEscape = errors.New("symlink target escapes allowed root")
	// ErrSymlinkLoop 表示符号链接解析检测到循环引用。
	ErrSymlinkLoop = errors.New("symlink cycle detected")
	// ErrSymlinkDepth 表示符号链接跳转深度超过安全上限（16 跳）。
	ErrSymlinkDepth = errors.New("symlink depth exceeded limit")
	// ErrFileTooLarge 表示文件体积超过安全读取上限。
	ErrFileTooLarge = errors.New("file exceeds maximum allowed size")
)

type pathLockEntry struct {
	mu   sync.Mutex
	refs int
}

var (
	pathLocksMu sync.Mutex
	pathLocks   = make(map[string]*pathLockEntry)
)

// AcquirePathLock 为指定路径获取进程内按规范物理路径维度的互斥锁，避免并发部署、扫描或快照回滚冲突。
func AcquirePathLock(targetPath, goos string) func() {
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
	if resolved, err := resolveSymlinkTarget(targetPath); err == nil && resolved != "" {
		return canonicalDirKey(resolved, goos)
	}
	return canonicalDirKey(targetPath, goos)
}

// resolveSymlinkTarget 最多跟随 16 跳符号链接定位最终目标路径，防范循环链接与超深跳转。
func resolveSymlinkTarget(targetPath string) (string, error) {
	if runtime.GOOS != "windows" && looksLikeWindowsPath(targetPath) {
		return targetPath, nil
	}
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

func validateProjectBindingRoot(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", fmt.Errorf("%w: empty project root", ErrInvalidPath)
	}
	if hasParentTraversal(s) {
		return "", fmt.Errorf("%w: project root %q", ErrPathTraversal, raw)
	}
	if !isAbsoluteCrossPlatformPath(s) {
		return "", fmt.Errorf("%w: project root %q must be absolute", ErrInvalidPath, raw)
	}
	return s, nil
}

// ValidateSkillRelPath 校验单技能在目标根目录下的相对路径（拒绝空字节、..、绝对路径、隐藏段、保留名及超深嵌套）。
func ValidateSkillRelPath(spec SkillClientSpec, raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", fmt.Errorf("%w: empty skill name", ErrInvalidPath)
	}
	if hasParentTraversal(s) {
		return "", fmt.Errorf("%w: skill name %q", ErrPathTraversal, raw)
	}
	if isAbsoluteCrossPlatformPath(s) || strings.HasPrefix(s, "/") || strings.HasPrefix(s, `\`) ||
		(len(s) >= 2 && isASCIIAlpha(s[0]) && s[1] == ':') {
		return "", fmt.Errorf("%w: skill name %q must be relative", ErrInvalidPath, raw)
	}

	norm := strings.ReplaceAll(s, "\\", "/")
	if strings.HasSuffix(norm, "/") {
		return "", fmt.Errorf("%w: skill name %q has trailing slash", ErrInvalidPath, raw)
	}
	segs := strings.Split(norm, "/")
	maxDepth := spec.MaxScanDepth
	if maxDepth <= 0 {
		maxDepth = 1
	}
	if len(segs) > maxDepth {
		return "", fmt.Errorf("%w: skill path %q exceeds max scan depth %d for client %q", ErrInvalidPath, raw, maxDepth, spec.ID)
	}

	reserved := map[string]bool{
		".trash":   true,
		".staging": true,
	}
	for _, r := range spec.ReservedNames {
		reserved[strings.ToLower(strings.TrimSpace(r))] = true
	}

	for i, seg := range segs {
		if seg == "" || seg == "." || seg == ".." {
			return "", fmt.Errorf("%w: invalid segment in skill path %q", ErrInvalidPath, raw)
		}
		if strings.HasPrefix(seg, ".") {
			return "", fmt.Errorf("%w: hidden segment %q not allowed in skill path", ErrReservedSkillName, seg)
		}
		if i == 0 && reserved[strings.ToLower(seg)] {
			return "", fmt.Errorf("%w: %q is reserved for client %q", ErrReservedSkillName, seg, spec.ID)
		}
		// 拒绝常见 Windows 非法文件名字符（控制字符、< > : " | ? *）
		for _, r := range seg {
			if r < 0x20 || strings.ContainsRune(`<>:"|?*`, r) {
				return "", fmt.Errorf("%w: illegal character in skill name %q", ErrInvalidPath, raw)
			}
		}
	}
	return strings.Join(segs, "/"), nil
}

// ValidateTargetRoot 校验并返回代理允许操作的目标技能根目录，拒绝任意未在白名单内、穿越或未授权写入的项目路径。
func ValidateTargetRoot(env Env, clientID, requestedPath string, forWrite bool, projects ...ProjectBinding) (SkillTargetRoot, error) {
	nenv := env.normalized()
	spec, ok := LookupSpec(nenv, clientID)
	if !ok {
		return SkillTargetRoot{}, fmt.Errorf("%w: unknown skill client %q", ErrPathNotWhitelisted, clientID)
	}

	req := strings.TrimSpace(requestedPath)
	if req == "" {
		return PrimaryGlobalTarget(spec.ID, nenv)
	}
	if hasParentTraversal(req) {
		return SkillTargetRoot{}, fmt.Errorf("%w: target root %q", ErrPathTraversal, requestedPath)
	}

	report := DiscoverTargets(nenv, DiscoverOptions{
		ClientIDs:        []string{spec.ID},
		Projects:         projects,
		IncludeOrca:      true,
		IncludeWSL:       true,
		IncludeUniversal: true,
	})

	projectWriteByRoot := make(map[string]bool, len(projects))
	for _, p := range projects {
		if cleanRoot, err := validateProjectBindingRoot(p.RootPath); err == nil {
			projectWriteByRoot[canonicalDirKey(cleanRoot, nenv.GOOS)] = p.WriteEnabled
		}
	}

	reqNorm := normalizeComparePath(req, nenv.GOOS)
	reqCanon := canonicalDirKey(req, nenv.GOOS)

	for _, t := range report.AllTargets {
		if t.ClientID != spec.ID {
			continue
		}
		tNorm := normalizeComparePath(t.Path, nenv.GOOS)
		tCanon := t.CanonicalPath
		if tCanon == "" {
			tCanon = canonicalDirKey(t.Path, nenv.GOOS)
		}
		if tNorm == reqNorm || (tCanon != "" && reqCanon != "" && tCanon == reqCanon) {
			if t.Origin == OriginProject && forWrite {
				if !projectWriteByRoot[canonicalDirKey(t.ProjectRoot, nenv.GOOS)] {
					return SkillTargetRoot{}, fmt.Errorf("%w: %s", ErrProjectWriteDisabled, t.ProjectRoot)
				}
			}
			return t, nil
		}
	}

	return SkillTargetRoot{}, fmt.Errorf("%w: %q is not an allowed skill root for client %q", ErrPathNotWhitelisted, requestedPath, spec.ID)
}

// ResolveWhitelistedSkillPath 校验目标根目录白名单与技能名合法性，并返回受限的最终目标技能路径。
// 若目标根目录已在磁盘存在，额外校验父目录经 EvalSymlinks 解析后严格位于根目录之内。
func ResolveWhitelistedSkillPath(
	env Env,
	clientID string,
	rootPath string,
	skillRelPath string,
	forWrite bool,
	projects ...ProjectBinding,
) (SkillTargetRoot, string, error) {
	nenv := env.normalized()
	target, err := ValidateTargetRoot(nenv, clientID, rootPath, forWrite, projects...)
	if err != nil {
		return SkillTargetRoot{}, "", err
	}
	spec, ok := LookupSpec(nenv, target.ClientID)
	if !ok {
		return SkillTargetRoot{}, "", fmt.Errorf("%w: unknown skill client %q", ErrPathNotWhitelisted, target.ClientID)
	}
	cleanRel, err := ValidateSkillRelPath(spec, skillRelPath)
	if err != nil {
		return SkillTargetRoot{}, "", err
	}

	segs := strings.Split(cleanRel, "/")
	fullPath := joinOSPath(nenv.GOOS, target.Path, segs...)

	// 真实主机路径执行词法 + EvalSymlinks 严格包含校验（仅检查父目录，允许末级单技能本身作为软链指向中央库）。
	if !(runtime.GOOS != "windows" && looksLikeWindowsPath(target.Path)) {
		parentDir := filepath.Dir(fullPath)
		if normalizeComparePath(parentDir, nenv.GOOS) != normalizeComparePath(target.Path, nenv.GOOS) {
			if _, err := ValidateContainedPath(target.Path, parentDir); err != nil {
				return SkillTargetRoot{}, "", err
			}
		}
		if _, err := validateLexicalContainment(target.Path, fullPath); err != nil {
			return SkillTargetRoot{}, "", err
		}
	}

	return target, fullPath, nil
}

// ValidateContainedPath 校验 targetPath 严格位于 rootDir 内部（包含词法检查与 EvalSymlinks 越界/悬空软链检查）。
func ValidateContainedPath(rootDir, targetPath string) (string, error) {
	if strings.TrimSpace(rootDir) == "" || strings.TrimSpace(targetPath) == "" {
		return "", fmt.Errorf("%w: empty root or target path", ErrInvalidPath)
	}
	if hasParentTraversal(targetPath) {
		return "", fmt.Errorf("%w: %q", ErrPathTraversal, targetPath)
	}

	absCand, err := validateLexicalContainment(rootDir, targetPath)
	if err != nil {
		return "", err
	}
	absRoot, err := filepath.Abs(rootDir)
	if err != nil {
		return "", err
	}

	realRoot, rootErr := filepath.EvalSymlinks(absRoot)
	if rootErr != nil {
		// 根目录尚未落盘时，仅词法包含检查即可通过。
		if os.IsNotExist(rootErr) {
			return absCand, nil
		}
		return "", rootErr
	}

	// 检查 targetPath 若本身为符号链接（含悬空软链或经由外部中间目录软链的悬空目标），
	// 解析目标及其最近存在的祖先真实路径后必须均落在 realRoot 内部。
	if lst, lerr := os.Lstat(absCand); lerr == nil && lst.Mode()&os.ModeSymlink != 0 {
		resolved, rerr := resolveSymlinkTarget(absCand)
		if rerr != nil {
			return "", rerr
		}
		if err := ensureResolvedOrAncestorInside(realRoot, resolved, targetPath); err != nil {
			return "", err
		}
	}

	if err := ensureResolvedOrAncestorInside(realRoot, absCand, targetPath); err != nil {
		return "", err
	}
	return absCand, nil
}

// ensureResolvedOrAncestorInside 校验 candidate 经 EvalSymlinks 解析后（若目标尚不存在则解析最近存在的祖先目录并拼接尾段）
// 严格位于 realRoot 内部，既兼容根目录本身经符号链接访问（如 macOS /var -> /private/var），
// 又彻底阻断中间父目录软链或悬空多跳软链越界。
func ensureResolvedOrAncestorInside(realRoot, candidate, origLabel string) error {
	if realCand, err := filepath.EvalSymlinks(candidate); err == nil {
		return ensureRelStrictlyInside(realRoot, realCand, origLabel)
	}
	var tail []string
	cur := filepath.Clean(candidate)
	for {
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		tail = append(tail, filepath.Base(cur))
		cur = parent
		if realAnc, err := filepath.EvalSymlinks(cur); err == nil {
			reconstructed := realAnc
			for i := len(tail) - 1; i >= 0; i-- {
				reconstructed = filepath.Join(reconstructed, tail[i])
			}
			return ensureRelStrictlyInside(realRoot, reconstructed, origLabel)
		}
	}
	return ensureRelStrictlyInside(realRoot, candidate, origLabel)
}

func validateLexicalContainment(rootDir, targetPath string) (string, error) {
	absRoot, err := filepath.Abs(rootDir)
	if err != nil {
		return "", err
	}
	absCand, err := filepath.Abs(targetPath)
	if err != nil {
		return "", err
	}
	rel, err := filepath.Rel(absRoot, absCand)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("%w: %q escapes root %q", ErrPathTraversal, targetPath, rootDir)
	}
	return absCand, nil
}

func ensureRelStrictlyInside(realRoot, realCand, origLabel string) error {
	absRoot, err := filepath.Abs(realRoot)
	if err != nil {
		return err
	}
	absCand, err := filepath.Abs(realCand)
	if err != nil {
		return err
	}
	rel, err := filepath.Rel(absRoot, absCand)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return fmt.Errorf("%w: %q resolves outside root", ErrSymlinkEscape, origLabel)
	}
	return nil
}

// ReadBoundedFile 以字节数上限安全读取常规文件；文件不存在时返回 (nil, false, nil)。
func ReadBoundedFile(targetPath string, maxBytes int64) ([]byte, bool, error) {
	if maxBytes <= 0 {
		maxBytes = DefaultMaxMetaFileBytes
	}
	f, err := os.Open(targetPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, false, nil
		}
		return nil, false, err
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil {
		return nil, true, err
	}
	if st.IsDir() {
		return nil, true, fmt.Errorf("%w: %q is a directory", ErrInvalidPath, targetPath)
	}
	if st.Size() > maxBytes {
		return nil, true, fmt.Errorf("%w: %q is %d bytes (limit %d)", ErrFileTooLarge, targetPath, st.Size(), maxBytes)
	}
	data, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
	if err != nil {
		return nil, true, err
	}
	if int64(len(data)) > maxBytes {
		return nil, true, fmt.Errorf("%w: %q exceeds limit %d", ErrFileTooLarge, targetPath, maxBytes)
	}
	return data, true, nil
}

// AtomicWriteFile 通过同目录临时文件、fsync 与原子重命名安全写入元数据文件（默认 0600 权限）。
func AtomicWriteFile(targetPath string, data []byte) error {
	resolved, err := resolveSymlinkTarget(targetPath)
	if err != nil {
		return err
	}
	dir := filepath.Dir(resolved)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}

	mode := os.FileMode(0o600)
	if st, err := os.Stat(resolved); err == nil {
		if st.IsDir() {
			return fmt.Errorf("%w: target path %q is a directory", ErrInvalidPath, resolved)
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
		tmpName := fmt.Sprintf(".%s.tmp.%s", baseName, randomHex(8))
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
