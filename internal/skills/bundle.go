package skills

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

var (
	// ErrArchiveTooLarge 表示压缩归档体积超过安全上限（默认 20 MiB）。
	ErrArchiveTooLarge = errors.New("skill archive exceeds compressed size limit")
	// ErrUncompressedTooLarge 表示解压后总字节数超过安全上限（默认 64 MiB）。
	ErrUncompressedTooLarge = errors.New("skill archive exceeds uncompressed size limit")
	// ErrTooManyFiles 表示归档文件数超过安全上限（默认 500 个）。
	ErrTooManyFiles = errors.New("skill archive exceeds file count limit")
	// ErrPathTraversal 表示归档包含路径穿越、绝对路径、盘符前缀或非法 NUL 字符（Zip-Slip / Tar-Slip）。
	ErrPathTraversal = errors.New("unsafe archive path traversal blocked")
	// ErrSymlinkBlocked 表示归档包含被安全策略硬阻断的符号链接。
	ErrSymlinkBlocked = errors.New("symlink inside skill archive is blocked")
	// ErrHardlinkBlocked 表示归档包含被安全策略硬阻断的硬链接。
	ErrHardlinkBlocked = errors.New("hardlink inside skill archive is blocked")
	// ErrSpecialFileBlocked 表示归档包含设备节点、命名管道、套接字等非法特殊文件。
	ErrSpecialFileBlocked = errors.New("special device or unsupported file type inside skill archive is blocked")
	// ErrUnsupportedArchive 表示无法识别的归档格式（仅支持 .tar.gz 与 .zip）。
	ErrUnsupportedArchive = errors.New("unsupported skill archive format")
)

// BundleOptions 控制归档打包与安全解包限额及行为。
type BundleOptions struct {
	MaxCompressedBytes   int64
	MaxUncompressedBytes int64
	MaxFileCount         int
	// StripSingleRootDir 为 true 时，若归档内全部有效文件都位于唯一顶层目录下（如 GitHub zipball），则自动剥离该前缀目录。
	StripSingleRootDir bool
}

// DefaultBundleOptions 返回规范定义的默认归档安全限额（20 MiB 压缩 / 64 MiB 解压 / 500 文件）。
func DefaultBundleOptions() BundleOptions {
	return BundleOptions{
		MaxCompressedBytes:   apitypes.SkillDefaultMaxCompressedBytes,
		MaxUncompressedBytes: apitypes.SkillDefaultMaxUncompressedBytes,
		MaxFileCount:         apitypes.SkillDefaultMaxFileCount,
	}
}

func resolveBundleOptions(opts *BundleOptions) BundleOptions {
	def := DefaultBundleOptions()
	if opts == nil {
		return def
	}
	out := *opts
	if out.MaxCompressedBytes <= 0 {
		out.MaxCompressedBytes = def.MaxCompressedBytes
	}
	if out.MaxUncompressedBytes <= 0 {
		out.MaxUncompressedBytes = def.MaxUncompressedBytes
	}
	if out.MaxFileCount <= 0 {
		out.MaxFileCount = def.MaxFileCount
	}
	return out
}

// safeFileMode 保留普通文件可执行位（0755 / 0644），严格剥离 setuid/setgid/sticky 与全局可写位。
func safeFileMode(mode os.FileMode) os.FileMode {
	if mode.Perm()&0111 != 0 {
		return 0o755
	}
	return 0o644
}

type packFileEntry struct {
	relSlash string
	fullPath string
	size     int64
	mode     os.FileMode
}

// PackTarGz 将技能目录确定性打包为安全 .tar.gz 流并写入 w，返回归档元信息与树哈希。
func PackTarGz(srcDir string, w io.Writer, opts *BundleOptions) (*apitypes.SkillBundleMeta, error) {
	cfg := resolveBundleOptions(opts)

	absRoot, err := filepath.Abs(srcDir)
	if err != nil {
		return nil, fmt.Errorf("resolve source dir %q: %w", srcDir, err)
	}
	realRoot, err := filepath.EvalSymlinks(absRoot)
	if err != nil {
		return nil, fmt.Errorf("eval symlinks for %q: %w", srcDir, err)
	}
	st, err := os.Stat(realRoot)
	if err != nil {
		return nil, err
	}
	if !st.IsDir() {
		return nil, fmt.Errorf("source path %q is not a directory", srcDir)
	}

	var files []packFileEntry
	var totalUncompressed int64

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
			if _, err := sanitizeArchiveRelPath(relSlash); err != nil {
				return err
			}

			linfo, err := os.Lstat(fullPath)
			if err != nil {
				return err
			}
			if linfo.Mode()&os.ModeSymlink != 0 || linfo.Mode()&fs.ModeIrregular != 0 {
				return fmt.Errorf("%w: %s", ErrSymlinkBlocked, relSlash)
			}
			if linfo.IsDir() {
				if err := walk(fullPath, relSlash); err != nil {
					return err
				}
				continue
			}
			if !linfo.Mode().IsRegular() {
				return fmt.Errorf("%w: %s", ErrSpecialFileBlocked, relSlash)
			}

			if len(files)+1 > cfg.MaxFileCount {
				return fmt.Errorf("%w: max %d files", ErrTooManyFiles, cfg.MaxFileCount)
			}
			totalUncompressed += linfo.Size()
			if totalUncompressed > cfg.MaxUncompressedBytes {
				return fmt.Errorf("%w: exceeds %d bytes", ErrUncompressedTooLarge, cfg.MaxUncompressedBytes)
			}
			files = append(files, packFileEntry{
				relSlash: relSlash,
				fullPath: fullPath,
				size:     linfo.Size(),
				mode:     safeFileMode(linfo.Mode()),
			})
		}
		return nil
	}

	if err := walk(realRoot, ""); err != nil {
		return nil, err
	}

	sort.Slice(files, func(i, j int) bool {
		return files[i].relSlash < files[j].relSlash
	})

	// 先在受限缓冲区内压缩，确保超出 MaxCompressedBytes 时绝不向下游写入超限字节流。
	var compressedBuf bytes.Buffer
	cw := &limitedWriter{w: &compressedBuf, limit: cfg.MaxCompressedBytes}
	gzw := gzip.NewWriter(cw)
	gzw.Header.ModTime = time.Time{}
	gzw.Header.OS = 255
	tw := tar.NewWriter(gzw)

	treeHasher := sha256.New()
	fileMetas := make([]apitypes.SkillFileEntry, 0, len(files))
	var actualUncompressed int64

	for _, f := range files {
		raw, err := os.ReadFile(f.fullPath)
		if err != nil {
			return nil, fmt.Errorf("read %s: %w", f.relSlash, err)
		}
		actualUncompressed += int64(len(raw))
		if actualUncompressed > cfg.MaxUncompressedBytes {
			return nil, fmt.Errorf("%w: exceeds %d bytes", ErrUncompressedTooLarge, cfg.MaxUncompressedBytes)
		}

		hdr := &tar.Header{
			Typeflag: tar.TypeReg,
			Name:     f.relSlash,
			Size:     int64(len(raw)),
			Mode:     int64(f.mode),
			ModTime:  time.Unix(0, 0).UTC(),
			Uid:      0,
			Gid:      0,
			Uname:    "",
			Gname:    "",
		}
		if err := tw.WriteHeader(hdr); err != nil {
			return nil, err
		}
		if _, err := tw.Write(raw); err != nil {
			return nil, err
		}

		norm, isBin := NormalizeFileContentForHash(raw)
		fsum := sha256.Sum256(norm)
		fhex := hex.EncodeToString(fsum[:])
		fmt.Fprintf(treeHasher, "F %s %d %s\n", f.relSlash, len(norm), fhex)

		isExec := f.mode&0111 != 0
		modeStr := "0644"
		if isExec {
			modeStr = "0755"
		}
		fileMetas = append(fileMetas, apitypes.SkillFileEntry{
			Path:         f.relSlash,
			Size:         int64(len(norm)),
			SHA256:       fhex,
			Mode:         modeStr,
			IsExecutable: isExec,
			IsBinary:     isBin,
		})
	}

	if err := tw.Close(); err != nil {
		return nil, err
	}
	if err := gzw.Close(); err != nil {
		return nil, err
	}

	compressedBytes := compressedBuf.Bytes()
	if int64(len(compressedBytes)) > cfg.MaxCompressedBytes {
		return nil, fmt.Errorf("%w: %d > %d", ErrArchiveTooLarge, len(compressedBytes), cfg.MaxCompressedBytes)
	}
	if w != nil {
		if _, err := w.Write(compressedBytes); err != nil {
			return nil, err
		}
	}

	archiveSum := sha256.Sum256(compressedBytes)
	return &apitypes.SkillBundleMeta{
		SHA256:            hex.EncodeToString(archiveSum[:]),
		TreeSHA256:        hex.EncodeToString(treeHasher.Sum(nil)),
		CompressedBytes:   int64(len(compressedBytes)),
		UncompressedBytes: actualUncompressed,
		FileCount:         len(fileMetas),
		Files:             fileMetas,
		CreatedAt:         time.Now().UTC(),
	}, nil
}

// PackTarGzBytes 将技能目录打包为内存中的 .tar.gz 字节切片。
func PackTarGzBytes(srcDir string, opts *BundleOptions) ([]byte, *apitypes.SkillBundleMeta, error) {
	var buf bytes.Buffer
	meta, err := PackTarGz(srcDir, &buf, opts)
	if err != nil {
		return nil, nil, err
	}
	return buf.Bytes(), meta, nil
}

// PackTarGzFile 将技能目录原子打包至目标 .tar.gz 文件路径。
func PackTarGzFile(srcDir, dstPath string, opts *BundleOptions) (*apitypes.SkillBundleMeta, error) {
	data, meta, err := PackTarGzBytes(srcDir, opts)
	if err != nil {
		return nil, err
	}
	if err := atomicWriteBytes(dstPath, data, 0o644); err != nil {
		return nil, err
	}
	return meta, nil
}

// UnpackArchiveBytes 按魔数自动识别 .zip 或 .tar.gz 并安全解包至 destDir。
func UnpackArchiveBytes(data []byte, destDir string, opts *BundleOptions) (*apitypes.SkillBundleMeta, error) {
	cfg := resolveBundleOptions(opts)
	if int64(len(data)) > cfg.MaxCompressedBytes {
		return nil, fmt.Errorf("%w: %d > %d", ErrArchiveTooLarge, len(data), cfg.MaxCompressedBytes)
	}
	if len(data) >= 2 && data[0] == 0x1f && data[1] == 0x8b {
		return UnpackTarGz(bytes.NewReader(data), destDir, &cfg)
	}
	if len(data) >= 4 && data[0] == 'P' && data[1] == 'K' && (data[2] == 0x03 || data[2] == 0x05) {
		return UnpackZip(bytes.NewReader(data), int64(len(data)), destDir, &cfg)
	}
	return nil, ErrUnsupportedArchive
}

// UnpackTarGz 从输入流安全解包 .tar.gz 到 destDir，执行体积、文件数、路径穿越、软硬链与设备节点全量硬阻断。
func UnpackTarGz(r io.Reader, destDir string, opts *BundleOptions) (*apitypes.SkillBundleMeta, error) {
	cfg := resolveBundleOptions(opts)

	// 严格限制读取的压缩字节上限（MaxCompressedBytes+1 用于检测超限），并同时计算压缩流 SHA-256。
	archiveHasher := sha256.New()
	limitedCompressed := io.LimitReader(r, cfg.MaxCompressedBytes+1)
	counting := &countingReader{r: io.TeeReader(limitedCompressed, archiveHasher)}

	gzr, err := gzip.NewReader(counting)
	if err != nil {
		if counting.n > cfg.MaxCompressedBytes {
			return nil, fmt.Errorf("%w: exceeds %d bytes", ErrArchiveTooLarge, cfg.MaxCompressedBytes)
		}
		return nil, fmt.Errorf("open gzip stream: %w", err)
	}
	defer gzr.Close()

	tr := tar.NewReader(gzr)

	var staged []stagedUnpackEntry
	var totalUncompressed int64
	var totalDecompressed int64 // 累计含被排除条目在内的全部解压字节数，防止通过 .git/* 构造解压炸弹
	fileCount := 0
	dirCount := 0
	totalEntries := 0
	maxDirs := cfg.MaxFileCount * 2
	maxTotalEntries := cfg.MaxFileCount * 4
	if maxTotalEntries < 2000 {
		maxTotalEntries = 2000
	}

	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			if counting.n > cfg.MaxCompressedBytes {
				return nil, fmt.Errorf("%w: exceeds %d bytes", ErrArchiveTooLarge, cfg.MaxCompressedBytes)
			}
			return nil, fmt.Errorf("read tar header: %w", err)
		}
		if counting.n > cfg.MaxCompressedBytes {
			return nil, fmt.Errorf("%w: exceeds %d bytes", ErrArchiveTooLarge, cfg.MaxCompressedBytes)
		}
		totalEntries++
		if totalEntries > maxTotalEntries {
			return nil, fmt.Errorf("%w: total archive entries exceed %d", ErrTooManyFiles, maxTotalEntries)
		}

		// 第一关：按文件类型硬阻断软链、硬链与特殊设备节点。
		switch hdr.Typeflag {
		case tar.TypeSymlink:
			return nil, fmt.Errorf("%w: %s", ErrSymlinkBlocked, hdr.Name)
		case tar.TypeLink:
			return nil, fmt.Errorf("%w: %s", ErrHardlinkBlocked, hdr.Name)
		case tar.TypeChar, tar.TypeBlock, tar.TypeFifo:
			return nil, fmt.Errorf("%w: %s (type %q)", ErrSpecialFileBlocked, hdr.Name, hdr.Typeflag)
		case tar.TypeXHeader, tar.TypeXGlobalHeader, tar.TypeGNULongName, tar.TypeGNULongLink:
			continue
		case tar.TypeDir:
			if isHarmlessRootDirName(hdr.Name) {
				continue
			}
			rel, err := sanitizeArchiveRelPath(hdr.Name)
			if err != nil {
				return nil, err
			}
			if ShouldExcludeRelPath(rel) {
				continue
			}
			dirCount++
			if dirCount > maxDirs {
				return nil, fmt.Errorf("%w: too many directories", ErrTooManyFiles)
			}
			staged = append(staged, stagedUnpackEntry{relPath: rel, isDir: true})
		case tar.TypeReg, tar.TypeRegA:
			rel, err := sanitizeArchiveRelPath(hdr.Name)
			if err != nil {
				return nil, err
			}
			if hdr.Size < 0 {
				return nil, fmt.Errorf("%w: negative size in %s", ErrUncompressedTooLarge, rel)
			}
			remainingBudget := cfg.MaxUncompressedBytes - totalDecompressed
			if hdr.Size > remainingBudget {
				return nil, fmt.Errorf("%w: exceeds %d bytes", ErrUncompressedTooLarge, cfg.MaxUncompressedBytes)
			}
			if ShouldExcludeRelPath(rel) {
				// 计入累计解压预算，彻底阻断用海量或超大 .git/* 隐藏文件制造解压炸弹。
				discarded, err := discardBounded(tr, remainingBudget)
				if err != nil {
					return nil, err
				}
				totalDecompressed += discarded
				continue
			}
			fileCount++
			if fileCount > cfg.MaxFileCount {
				return nil, fmt.Errorf("%w: max %d files", ErrTooManyFiles, cfg.MaxFileCount)
			}
			data, err := readBounded(tr, remainingBudget)
			if err != nil {
				return nil, err
			}
			totalDecompressed += int64(len(data))
			totalUncompressed += int64(len(data))
			staged = append(staged, stagedUnpackEntry{
				relPath: rel,
				mode:    safeFileMode(os.FileMode(hdr.Mode)),
				data:    data,
			})
		default:
			return nil, fmt.Errorf("%w: %s (type %d)", ErrSpecialFileBlocked, hdr.Name, hdr.Typeflag)
		}
	}

	// 读取剩余尾部字节以确认总压缩体积未超过上限并得到完整 SHA-256。
	if _, err := io.Copy(io.Discard, counting); err != nil {
		return nil, err
	}
	if counting.n > cfg.MaxCompressedBytes {
		return nil, fmt.Errorf("%w: exceeds %d bytes", ErrArchiveTooLarge, cfg.MaxCompressedBytes)
	}

	stripPrefix := ""
	if cfg.StripSingleRootDir {
		stripPrefix = detectSingleRootPrefix(stagedFilesFromUnpack(staged))
	}

	return materializeStagedUnpackEntries(destDir, staged, stripPrefix, hex.EncodeToString(archiveHasher.Sum(nil)), counting.n, totalUncompressed)
}

// UnpackZip 从随机读流安全解包 .zip 到 destDir，防 Zip-Slip、Zip Bomb、软链与特殊文件。
func UnpackZip(r io.ReaderAt, size int64, destDir string, opts *BundleOptions) (*apitypes.SkillBundleMeta, error) {
	cfg := resolveBundleOptions(opts)
	if size < 0 {
		return nil, fmt.Errorf("%w: negative zip size", ErrUnsupportedArchive)
	}
	if size > cfg.MaxCompressedBytes {
		return nil, fmt.Errorf("%w: %d > %d", ErrArchiveTooLarge, size, cfg.MaxCompressedBytes)
	}

	// 计算原始归档 SHA-256。
	archiveHasher := sha256.New()
	if _, err := io.Copy(archiveHasher, io.NewSectionReader(r, 0, size)); err != nil {
		return nil, fmt.Errorf("hash zip archive: %w", err)
	}

	zr, err := zip.NewReader(r, size)
	if err != nil {
		return nil, fmt.Errorf("open zip archive: %w", err)
	}

	type stagedEntry = stagedUnpackEntry
	var staged []stagedEntry
	var totalUncompressed int64
	fileCount := 0
	dirCount := 0
	maxDirs := cfg.MaxFileCount * 2
	maxTotalEntries := cfg.MaxFileCount * 4
	if maxTotalEntries < 2000 {
		maxTotalEntries = 2000
	}
	if len(zr.File) > maxTotalEntries {
		return nil, fmt.Errorf("%w: total zip entries exceed %d", ErrTooManyFiles, maxTotalEntries)
	}

	for _, f := range zr.File {
		mode := f.Mode()
		// 第一关：拦截符号链接与特殊设备类型。
		if mode&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("%w: %s", ErrSymlinkBlocked, f.Name)
		}
		if mode&(os.ModeDevice|os.ModeCharDevice|os.ModeNamedPipe|os.ModeSocket) != 0 {
			return nil, fmt.Errorf("%w: %s", ErrSpecialFileBlocked, f.Name)
		}

		isDir := f.FileInfo().IsDir() || strings.HasSuffix(f.Name, "/")
		if isDir && isHarmlessRootDirName(f.Name) {
			continue
		}
		rel, err := sanitizeArchiveRelPath(f.Name)
		if err != nil {
			return nil, err
		}
		if ShouldExcludeRelPath(rel) {
			continue
		}

		if isDir {
			dirCount++
			if dirCount > maxDirs {
				return nil, fmt.Errorf("%w: too many directories", ErrTooManyFiles)
			}
			staged = append(staged, stagedUnpackEntry{relPath: rel, isDir: true})
			continue
		}

		fileCount++
		if fileCount > cfg.MaxFileCount {
			return nil, fmt.Errorf("%w: max %d files", ErrTooManyFiles, cfg.MaxFileCount)
		}

		remaining := cfg.MaxUncompressedBytes - totalUncompressed
		if f.UncompressedSize64 > uint64(remaining) {
			return nil, fmt.Errorf("%w: exceeds %d bytes", ErrUncompressedTooLarge, cfg.MaxUncompressedBytes)
		}

		rc, err := f.Open()
		if err != nil {
			return nil, fmt.Errorf("open zip entry %s: %w", rel, err)
		}
		data, readErr := readBounded(rc, remaining)
		closeErr := rc.Close()
		if readErr != nil {
			return nil, readErr
		}
		if closeErr != nil {
			return nil, closeErr
		}

		totalUncompressed += int64(len(data))
		staged = append(staged, stagedEntry{
			relPath: rel,
			mode:    safeFileMode(mode),
			data:    data,
		})
	}

	stripPrefix := ""
	if cfg.StripSingleRootDir {
		stripPrefix = detectSingleRootPrefix(stagedFilesFromUnpack(staged))
	}

	return materializeStagedUnpackEntries(destDir, staged, stripPrefix, hex.EncodeToString(archiveHasher.Sum(nil)), size, totalUncompressed)
}

// UnpackZipFile 从磁盘读取并安全解包 .zip 文件。
func UnpackZipFile(zipPath, destDir string, opts *BundleOptions) (*apitypes.SkillBundleMeta, error) {
	f, err := os.Open(zipPath)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	return UnpackZip(f, info.Size(), destDir, opts)
}

type stagedUnpackEntry struct {
	relPath string
	mode    os.FileMode
	data    []byte
	isDir   bool
}

func stagedFilesFromUnpack(entries []stagedUnpackEntry) []string {
	var out []string
	for _, e := range entries {
		if !e.isDir {
			out = append(out, e.relPath)
		}
	}
	return out
}

func detectSingleRootPrefix(filePaths []string) string {
	if len(filePaths) == 0 {
		return ""
	}
	var common string
	for _, p := range filePaths {
		idx := strings.IndexByte(p, '/')
		if idx <= 0 {
			// 有文件直接位于根目录，不能剥离。
			return ""
		}
		head := p[:idx]
		if common == "" {
			common = head
		} else if common != head {
			return ""
		}
	}
	return common
}

// materializeStagedUnpackEntries 将通过全部安全校验的归档条目写入目标目录，并在每一步校验路径严格位于目标根目录内。
func materializeStagedUnpackEntries(destDir string, entries []stagedUnpackEntry, stripPrefix, archiveSHA256 string, compressedBytes, uncompressedBytes int64) (*apitypes.SkillBundleMeta, error) {
	if err := os.MkdirAll(destDir, 0o755); err != nil {
		return nil, fmt.Errorf("create destination dir %q: %w", destDir, err)
	}
	absDest, err := filepath.Abs(destDir)
	if err != nil {
		return nil, err
	}
	realDest, err := filepath.EvalSymlinks(absDest)
	if err != nil {
		return nil, err
	}

	// 去重并确保所有路径都在 realDest 内部且不会通过已存在符号链接逃逸。
	type finalFile struct {
		rel  string
		mode os.FileMode
		data []byte
	}
	fileMap := make(map[string]finalFile)
	var dirs []string

	for _, e := range entries {
		rel := e.relPath
		if stripPrefix != "" {
			if rel == stripPrefix {
				continue
			}
			rel = strings.TrimPrefix(rel, stripPrefix+"/")
		}
		cleanRel, err := sanitizeArchiveRelPath(rel)
		if err != nil {
			return nil, err
		}
		if ShouldExcludeRelPath(cleanRel) {
			continue
		}
		if e.isDir {
			dirs = append(dirs, cleanRel)
			continue
		}
		fileMap[cleanRel] = finalFile{
			rel:  cleanRel,
			mode: safeFileMode(e.mode),
			data: e.data,
		}
	}

	for _, d := range dirs {
		targetDir, err := resolveSafeDestPath(realDest, d)
		if err != nil {
			return nil, err
		}
		if err := ensureNoSymlinkAncestor(realDest, d); err != nil {
			return nil, err
		}
		if err := os.MkdirAll(targetDir, 0o755); err != nil {
			return nil, err
		}
	}

	keys := make([]string, 0, len(fileMap))
	for k := range fileMap {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	treeHasher := sha256.New()
	fileMetas := make([]apitypes.SkillFileEntry, 0, len(keys))
	for _, k := range keys {
		ff := fileMap[k]
		targetPath, err := resolveSafeDestPath(realDest, ff.rel)
		if err != nil {
			return nil, err
		}
		// 在调用 os.MkdirAll 之前逐段检查现有祖先目录，绝不沿着已存在的符号链接在外部建目录。
		if err := ensureNoSymlinkAncestor(realDest, ff.rel); err != nil {
			return nil, err
		}
		parentDir := filepath.Dir(targetPath)
		if err := os.MkdirAll(parentDir, 0o755); err != nil {
			return nil, err
		}
		// 再次验证父目录真实路径仍在 realDest 内部，防止并发符号链接劫持。
		realParent, err := filepath.EvalSymlinks(parentDir)
		if err != nil || !isPathWithinRoot(realDest, realParent) {
			return nil, fmt.Errorf("%w: parent directory escapes destination root for %s", ErrSymlinkBlocked, ff.rel)
		}
		// 若目标路径已存在符号链接则拒绝覆盖写入。
		if linfo, err := os.Lstat(targetPath); err == nil && linfo.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("%w: refusing to write through existing symlink %s", ErrSymlinkBlocked, ff.rel)
		}
		if err := os.WriteFile(targetPath, ff.data, ff.mode); err != nil {
			return nil, err
		}
		// 在 Unix 上显式确保权限位（绕过 umask 对可执行位的影响时仅确保预期模式）。
		_ = os.Chmod(targetPath, ff.mode)

		norm, isBin := NormalizeFileContentForHash(ff.data)
		fsum := sha256.Sum256(norm)
		fhex := hex.EncodeToString(fsum[:])
		fmt.Fprintf(treeHasher, "F %s %d %s\n", ff.rel, len(norm), fhex)

		isExec := ff.mode&0111 != 0
		modeStr := "0644"
		if isExec {
			modeStr = "0755"
		}
		fileMetas = append(fileMetas, apitypes.SkillFileEntry{
			Path:         ff.rel,
			Size:         int64(len(norm)),
			SHA256:       fhex,
			Mode:         modeStr,
			IsExecutable: isExec,
			IsBinary:     isBin,
		})
	}

	return &apitypes.SkillBundleMeta{
		SHA256:            archiveSHA256,
		TreeSHA256:        hex.EncodeToString(treeHasher.Sum(nil)),
		CompressedBytes:   compressedBytes,
		UncompressedBytes: uncompressedBytes,
		FileCount:         len(fileMetas),
		Files:             fileMetas,
		CreatedAt:         time.Now().UTC(),
	}, nil
}

func resolveSafeDestPath(realDest, cleanRel string) (string, error) {
	candidate := filepath.Join(realDest, filepath.FromSlash(cleanRel))
	absCand, err := filepath.Abs(candidate)
	if err != nil {
		return "", err
	}
	if !isPathWithinRoot(realDest, absCand) || absCand == realDest {
		return "", fmt.Errorf("%w: %q escapes destination root", ErrPathTraversal, cleanRel)
	}
	return absCand, nil
}

// ensureNoSymlinkAncestor 在执行 os.MkdirAll 之前逐段检查已存在路径前缀，
// 一旦发现任意祖先组件为符号链接或联接即立刻阻断，防止 MkdirAll 穿越到目标目录外部创建子目录。
func ensureNoSymlinkAncestor(realDest, cleanRel string) error {
	parts := strings.Split(cleanRel, "/")
	cur := realDest
	for _, seg := range parts {
		if seg == "" || seg == "." {
			continue
		}
		cur = filepath.Join(cur, seg)
		linfo, err := os.Lstat(cur)
		if err != nil {
			if os.IsNotExist(err) {
				// 该段及之后路径尚不存在，后续 MkdirAll 只会在已验证的真实目录内新建普通目录。
				return nil
			}
			return err
		}
		if linfo.Mode()&os.ModeSymlink != 0 || linfo.Mode()&fs.ModeIrregular != 0 {
			return fmt.Errorf("%w: existing symlink/junction component at %q", ErrSymlinkBlocked, cleanRel)
		}
		if resolved, err := filepath.EvalSymlinks(cur); err != nil || !isPathWithinRoot(realDest, resolved) {
			return fmt.Errorf("%w: component %q resolves outside destination root", ErrSymlinkBlocked, cleanRel)
		}
	}
	return nil
}

func isHarmlessRootDirName(raw string) bool {
	return raw == "." || raw == "./" || raw == ".\\"
}

func readBounded(r io.Reader, limit int64) ([]byte, error) {
	if limit < 0 {
		return nil, ErrUncompressedTooLarge
	}
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("%w: exceeds %d bytes", ErrUncompressedTooLarge, limit)
	}
	return data, nil
}

func discardBounded(r io.Reader, limit int64) (int64, error) {
	if limit < 0 {
		return 0, ErrUncompressedTooLarge
	}
	n, err := io.Copy(io.Discard, io.LimitReader(r, limit+1))
	if err != nil {
		return n, err
	}
	if n > limit {
		return n, fmt.Errorf("%w: exceeds %d bytes", ErrUncompressedTooLarge, limit)
	}
	return n, nil
}

type countingReader struct {
	r io.Reader
	n int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	return n, err
}

type limitedWriter struct {
	w     io.Writer
	n     int64
	limit int64
}

func (lw *limitedWriter) Write(p []byte) (int, error) {
	if lw.n+int64(len(p)) > lw.limit {
		return 0, fmt.Errorf("%w: exceeds %d bytes", ErrArchiveTooLarge, lw.limit)
	}
	n, err := lw.w.Write(p)
	lw.n += int64(n)
	return n, err
}

// atomicWriteBytes 通过同目录临时文件 + rename 实现原子落盘，避免写入中断导致文件损坏。
func atomicWriteBytes(targetPath string, data []byte, perm os.FileMode) error {
	parent := filepath.Dir(targetPath)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(parent, ".skill-tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, targetPath); err != nil {
		return err
	}
	cleanup = false
	return nil
}
